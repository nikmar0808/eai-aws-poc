# The database's two fixed pieces (Stage 3). The database itself is created and removed with each session
# (infra/session); these two stay, like the network they belong to. Both are free, and neither changes between
# sessions, so keeping them here means a session creates one database and nothing around it, and a change to the
# database's settings goes through a reviewed pull request and HCP Terraform's plan, like any other foundation change.
#
#   subnet group eai-aws-poc-database: private-a (1a) + private-b (1b)   where RDS may place the database
#   parameter group eai-aws-poc-postgres16                                the database's settings file
#   (security group eai-aws-poc-database, 5432 from the machine only: network.tf, Stage 1A)

# Which subnets the database may live in. RDS requires subnets in at least two availability zones even for a database
# that runs in one, so that a standby or a restore can be placed in the other. Both are private: no route to or from
# the internet. The session layer pins the database to ap-south-1b, the machine's zone (db.t4g.micro is not offered
# in 1a; Stage 3 pre-check, round 0).
resource "aws_db_subnet_group" "database" {
  name        = "eai-aws-poc-database"
  description = "RDS PostgreSQL: the two private subnets"
  subnet_ids  = [aws_subnet.this["private-a"].id, aws_subnet.this["private-b"].id]
  tags        = merge(local.tags, { Name = "eai-aws-poc-database" })
}

# The database's settings (the Oracle spfile, or init.ora). AWS's own group default.postgres16 cannot be changed, so a
# copy of its family is made with two settings changed. Every other setting keeps AWS's default.
resource "aws_db_parameter_group" "postgres16" {
  name        = "eai-aws-poc-postgres16"
  family      = "postgres16" # PostgreSQL 16.x (the database runs 16.16)
  description = "PostgreSQL 16 for Debezium: logical replication on, slot WAL capped at 2 GB"
  tags        = merge(local.tags, { Name = "eai-aws-poc-postgres16" })

  # 1 = wal_level logical: the change log carries enough for Debezium to rebuild each row change. Static: it applies
  # when the database starts. A database CREATED with this group starts with it (pre-check round 1: "in-sync", no
  # manual reboot); a later change here would need a reboot of a running database.
  parameter {
    name         = "rds.logical_replication"
    value        = "1"
    apply_method = "pending-reboot" # AWS refuses "immediate" for a static parameter
  }

  # The most change log (MB) one replication slot may hold back. Default -1: no limit, so a slot nobody reads fills the
  # 20 GB disk. With 2048, such a slot is invalidated after 2 GB instead (its reader must start again), and the
  # database keeps running. Dynamic: applies at once.
  parameter {
    name         = "max_slot_wal_keep_size"
    value        = "2048"
    apply_method = "immediate"
  }
}
