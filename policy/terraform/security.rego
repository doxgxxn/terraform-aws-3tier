# Policy-as-code gate for terraform plans (OPA / Conftest).
#
# Input: `terraform show -json <planfile>` output. Every rule inspects
# resource_changes that CREATE or UPDATE resources, so a plan that would
# introduce a violation fails CI before anything reaches AWS.
#
# Run:   conftest test --policy policy/terraform plan.json
# Test:  conftest verify --policy policy/terraform

package main

import rego.v1

# Resources the plan is about to create or update.
managed(rc) if "create" in rc.change.actions
managed(rc) if "update" in rc.change.actions

# ---------------------------------------------------------------------------
# SG-001: no security group ingress open to the world except web ports.
# The ALB terminates 80/443 by design; anything else from 0.0.0.0/0 is a hole.
# ---------------------------------------------------------------------------

allowed_public_ports := {80, 443}

deny contains msg if {
	some rc in input.resource_changes
	rc.type == "aws_vpc_security_group_ingress_rule"
	managed(rc)
	rc.change.after.cidr_ipv4 == "0.0.0.0/0"
	not rc.change.after.from_port in allowed_public_ports
	msg := sprintf(
		"SG-001 %s: ingress from 0.0.0.0/0 on port %v — only 80/443 may face the internet",
		[rc.address, rc.change.after.from_port],
	)
}

# ---------------------------------------------------------------------------
# RDS-001/002: databases are never public and always encrypted at rest.
# ---------------------------------------------------------------------------

deny contains msg if {
	some rc in input.resource_changes
	rc.type == "aws_db_instance"
	managed(rc)
	rc.change.after.publicly_accessible == true
	msg := sprintf("RDS-001 %s: publicly_accessible must be false", [rc.address])
}

deny contains msg if {
	some rc in input.resource_changes
	rc.type == "aws_db_instance"
	managed(rc)
	not rc.change.after.storage_encrypted == true
	msg := sprintf("RDS-002 %s: storage_encrypted must be true", [rc.address])
}

# ---------------------------------------------------------------------------
# ECS-001/002: containers run unprivileged on an immutable root filesystem.
# container_definitions is a JSON string inside the plan — unmarshal it.
# ---------------------------------------------------------------------------

deny contains msg if {
	some rc in input.resource_changes
	rc.type == "aws_ecs_task_definition"
	managed(rc)
	some c in json.unmarshal(rc.change.after.container_definitions)
	c.privileged == true
	msg := sprintf("ECS-001 %s: container %q must not run privileged", [rc.address, c.name])
}

deny contains msg if {
	some rc in input.resource_changes
	rc.type == "aws_ecs_task_definition"
	managed(rc)
	some c in json.unmarshal(rc.change.after.container_definitions)
	not object.get(c, "readonlyRootFilesystem", false) == true
	msg := sprintf("ECS-002 %s: container %q must set readonlyRootFilesystem", [rc.address, c.name])
}

# ---------------------------------------------------------------------------
# NET-001: subnets never auto-assign public IPs; dev's NAT-less tasks get
# theirs explicitly at the ECS service level, which keeps the decision visible.
# ---------------------------------------------------------------------------

deny contains msg if {
	some rc in input.resource_changes
	rc.type == "aws_subnet"
	managed(rc)
	rc.change.after.map_public_ip_on_launch == true
	msg := sprintf("NET-001 %s: map_public_ip_on_launch must be false", [rc.address])
}

# ---------------------------------------------------------------------------
# IAM-001: no Allow-all inline policies (Action:* together with Resource:*).
# ---------------------------------------------------------------------------

star_actions(s) if s.Action == "*"
star_actions(s) if "*" in s.Action

star_resources(s) if s.Resource == "*"
star_resources(s) if "*" in s.Resource

deny contains msg if {
	some rc in input.resource_changes
	rc.type in {"aws_iam_role_policy", "aws_iam_policy"}
	managed(rc)
	some s in json.unmarshal(rc.change.after.policy).Statement
	s.Effect == "Allow"
	star_actions(s)
	star_resources(s)
	msg := sprintf("IAM-001 %s: Allow * on * is forbidden — scope actions and resources", [rc.address])
}
