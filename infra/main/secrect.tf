#a box hold app secrect like .env but aws version

resource "aws_secretsmanager_secret" "django_key" {
  name                    = "${var.project}/django-secret-key"
  description             = "Django SECRET_KEY"
  recovery_window_in_days = 0

  tags = {
    Name = "${var.project}-django-secret-key"
  }
}
#Create a key by running this cmd 
#aws secretsmanager put-secret-value \
 #--secret-id djangoapp/django-secret-key \
  #-secret-string "$(python3 -c 'import secrets; print(secrets.token_urlsafe(50))')"

  