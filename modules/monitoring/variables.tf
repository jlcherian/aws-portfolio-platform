variable "name" {
  description = "Prefix for alarm names, e.g. portfolio-dev"
  type        = string
}

variable "alb_arn_suffix" {
  description = "The load balancer's short ID that CloudWatch uses"
  type        = string
}

variable "cluster_name" {
  description = "The ECS cluster to watch"
  type        = string
}

variable "service_name" {
  description = "The ECS service to watch"
  type        = string
}