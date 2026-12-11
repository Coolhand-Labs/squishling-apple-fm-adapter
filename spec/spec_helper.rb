# frozen_string_literal: true

require "simplecov"
require "squishling/apple_fm"

module AdapterHelpers
  # Expects the block to raise error_class with a message that matches and carries none of the system's own words.
  def expect_clean_refusal(error_class, message, system_text, &action)
    expect(&action).to raise_error(error_class) do |error|
      expect(error.message).to match(message)
      expect(error.message).not_to match(system_text)
    end
  end

  # An Adapter::Request for specs that call the adapter directly.
  def adapter_request(schema: nil, **overrides)
    schema ||= { "name" => "Response", "strict" => true,
                 "schema" => { "type" => "object", "properties" => { "label" => { "type" => "string" } },
                               "required" => ["label"], "additionalProperties" => false } }
    Squishling::Adapter::Request.new(label: "Klass#call", model: "apple", provider: nil, instructions: "Classify.",
      messages: [{ role: :user, content: "hi" }], schema:, params: {}, **overrides)
  end
end

RSpec.configure do |config|
  config.include AdapterHelpers
  config.after { Squishling.reset_config! }
end
