variable "region" {
  description = "AWS region"
  type        = string
  default     = "us-east-1"

}

variable "project" {
  description = "Project name, used in resource name and tags"
  default     = "djangoapp"
}

variable "vpc_cidr" {
  description = "IP range for the VPC"
  type        = string
  default     = "10.0.0.0/16"
}

# the port gunicorn listens on inside the container
variable "app_port" {
  description = "Port the Django container listens on"
  type        = number
  default     = 8000
}

variable "image_tag" {
  description = "Image tag in ECR to run"
  type        = string
  default     = "v1"
}