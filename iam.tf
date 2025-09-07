resource "aws_iam_role" "immune_g2_ec2_role" {
  name = "immune-g2-ec2-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action    = "sts:AssumeRole"
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy" "immune_g2_s3_access" {
  name = "immune-g2-s3-access"
  role = aws_iam_role.immune_g2_ec2_role.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:ListBucket"]
        Resource = [
          "arn:aws:s3:::immune-g2-s3-01-2",
          "arn:aws:s3:::immune-g2-s3-01-2/*"
        ]
      }
    ]
  })
}

resource "aws_iam_instance_profile" "immune_g2_ec2_profile" {
  name = "immune-g2-ec2-profile"
  role = aws_iam_role.immune_g2_ec2_role.name
}