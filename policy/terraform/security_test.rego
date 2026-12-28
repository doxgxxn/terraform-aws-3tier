# Unit tests for the plan policies. Run with:
#   conftest verify --policy policy/terraform

package main

import rego.v1

plan(rcs) := {"resource_changes": rcs}

sg_rule(port, cidr) := {
	"address": "module.x.aws_vpc_security_group_ingress_rule.t",
	"type": "aws_vpc_security_group_ingress_rule",
	"change": {"actions": ["create"], "after": {"cidr_ipv4": cidr, "from_port": port, "to_port": port, "ip_protocol": "tcp"}},
}

# --- SG-001 ---

test_sg_world_ssh_denied if {
	count(deny) == 1 with input as plan([sg_rule(22, "0.0.0.0/0")])
}

test_sg_world_http_allowed if {
	count(deny) == 0 with input as plan([sg_rule(80, "0.0.0.0/0")])
}

test_sg_world_https_allowed if {
	count(deny) == 0 with input as plan([sg_rule(443, "0.0.0.0/0")])
}

test_sg_internal_any_port_allowed if {
	count(deny) == 0 with input as plan([sg_rule(5432, "10.0.0.0/16")])
}

test_sg_noop_change_ignored if {
	count(deny) == 0 with input as plan([{
		"address": "a", "type": "aws_vpc_security_group_ingress_rule",
		"change": {"actions": ["no-op"], "after": {"cidr_ipv4": "0.0.0.0/0", "from_port": 22}},
	}])
}

# --- RDS-001 / RDS-002 ---

db(public, encrypted) := {
	"address": "module.rds.aws_db_instance.this",
	"type": "aws_db_instance",
	"change": {"actions": ["create"], "after": {"publicly_accessible": public, "storage_encrypted": encrypted}},
}

test_rds_public_denied if {
	count(deny) == 1 with input as plan([db(true, true)])
}

test_rds_unencrypted_denied if {
	count(deny) == 1 with input as plan([db(false, false)])
}

test_rds_private_encrypted_allowed if {
	count(deny) == 0 with input as plan([db(false, true)])
}

# --- ECS-001 / ECS-002 ---

task(containers) := {
	"address": "module.app.aws_ecs_task_definition.app",
	"type": "aws_ecs_task_definition",
	"change": {"actions": ["create"], "after": {"container_definitions": json.marshal(containers)}},
}

test_ecs_privileged_denied if {
	count(deny) == 1 with input as plan([task([{"name": "app", "privileged": true, "readonlyRootFilesystem": true}])])
}

test_ecs_writable_rootfs_denied if {
	count(deny) == 1 with input as plan([task([{"name": "app"}])])
}

test_ecs_hardened_allowed if {
	count(deny) == 0 with input as plan([task([{"name": "app", "readonlyRootFilesystem": true}])])
}

# --- NET-001 ---

test_subnet_auto_public_ip_denied if {
	count(deny) == 1 with input as plan([{
		"address": "module.network.aws_subnet.public[0]",
		"type": "aws_subnet",
		"change": {"actions": ["create"], "after": {"map_public_ip_on_launch": true}},
	}])
}

# --- IAM-001 ---

iam(statements) := {
	"address": "aws_iam_role_policy.t",
	"type": "aws_iam_role_policy",
	"change": {"actions": ["create"], "after": {"policy": json.marshal({"Version": "2012-10-17", "Statement": statements})}},
}

test_iam_star_star_denied if {
	count(deny) == 1 with input as plan([iam([{"Effect": "Allow", "Action": "*", "Resource": "*"}])])
}

test_iam_star_list_denied if {
	count(deny) == 1 with input as plan([iam([{"Effect": "Allow", "Action": ["*"], "Resource": ["*"]}])])
}

test_iam_scoped_allowed if {
	count(deny) == 0 with input as plan([iam([{"Effect": "Allow", "Action": ["s3:GetObject"], "Resource": "arn:aws:s3:::b/*"}])])
}
