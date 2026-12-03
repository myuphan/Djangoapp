#SG(ALB,APP)
resource "aws_security_group" "alb" {
  name        = "${var.project}-alb-sg"
  description = "Load balancer: public HTTP"
  vpc_id      = aws_vpc.main.id

  tags = { Name = "${var.project}-alb-sg" }
}


resource "aws_vpc_security_group_ingress_rule" "alb" {
  security_group_id = aws_security_group.alb.id
  description       = "Receive HTTP from anywhere"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80

}

resource "aws_vpc_security_group_egress_rule" "alb" {
  security_group_id            = aws_security_group.alb.id
  description                  = "Inside VPC only - sg- security_group_id "
  referenced_security_group_id = aws_security_group.app.id
  ip_protocol                  = "tcp"
  from_port                    = var.app_port
  to_port                      = var.app_port

}

resource "aws_security_group" "app" {
  name        = "${var.project}-app-sg"
  description = "sg for djangoapp"
  vpc_id      = aws_vpc.main.id
  tags        = { Name = "${var.project}-app-sg" }


}

resource "aws_vpc_security_group_ingress_rule" "app" {
  security_group_id            = aws_security_group.app.id
  description                  = "traffic from alb"
  referenced_security_group_id = aws_security_group.alb.id
  ip_protocol                  = "tcp"
  from_port                    = var.app_port
  to_port                      = var.app_port
  tags                         = { Name = "${var.project}-app-sg" }
}
resource "aws_vpc_security_group_egress_rule" "app" {
  security_group_id = aws_security_group.app.id
  description       = "all outbound (RDS, AWS services)"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}