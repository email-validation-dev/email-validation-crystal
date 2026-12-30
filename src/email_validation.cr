# The official Crystal client for the email-validation.org API.
#
# ```
# require "email_validation"
#
# client = EmailValidation::Client.new(ENV["EV_API_KEY"])
# result = client.validate("accepted@sandbox.email-validation.org")
# puts result.status
# ```
require "./email_validation/version"
require "./email_validation/vocabulary"
require "./email_validation/errors"
require "./email_validation/models"
require "./email_validation/transport"
require "./email_validation/http_transport"
require "./email_validation/client"
require "./email_validation/part_file"
require "./email_validation/bulk"
require "./email_validation/webhooks"
