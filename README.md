# squishling-apple_fm

[Squishling](https://github.com/Coolhand-Labs/squishling) adapter for **Apple Intelligence**: run your Ruby LLM calls
on the on-device model built into macOS 26 and later (Apple Foundation Models). No API key, no network, no cost, so
you can try Squishling and develop against it locally, then run production on a hosted model.

```ruby
# Gemfile
gem "squishling"
gem "squishling-apple_fm", group: :development
```

```ruby
Squishling.configure do |config|
  config.adapter = :apple_fm if Rails.env.development?   # or any check that says "on my Mac"
end

class SentimentClassifier
  include Squishling

  purpose "Classify the sentiment of the review."
  output_schema do
    string :sentiment, enum: %w[positive negative neutral]
    optional(:quote) { string }
  end
end

SentimentClassifier.call(review: "Loved it, would buy again!")
# => #<data sentiment="positive", quote=nil>, the same typed result a hosted model returns
```

## Requirements

- macOS 26 or later on Apple Silicon, with **Apple Intelligence turned on** (System Settings).
- Xcode or its Command Line Tools (`xcode-select --install`). Apple's FoundationModels framework is Swift-only, so the
  gem bundles a small Swift program and compiles it with your `swiftc` the first time it is needed (a few seconds). The
  binary is cached under `~/Library/Caches/squishling/apple_fm`, so later calls start in under a second.
- Ruby 3.3+ and Squishling 0.5 or later.

It adds no other gem, runs no server, and makes no network request.

## Options

```ruby
config.adapter = { type: :apple_fm, timeout: 60 }
```

| Option | Default | Description |
|---|---|---|
| `timeout` | `120` | Seconds to wait for an answer before the call fails with an `LLMError`. |
| `helper` | compiled from the bundled source | The path of a prebuilt helper to run instead. |
| `cache_dir` | `~/Library/Caches/squishling/apple_fm` (or under `$XDG_CACHE_HOME`) | Where compiled helpers are kept. |
| `ignore_unsupported_params` | `false` | Drop params the on-device model has no equivalent for instead of raising ([details](docs/how-it-works.md#ignoring-unsupported-params)). |

The system has one model, so `model:` and `provider:` are ignored. `temperature` and `max_output_tokens` are sent;
a temperature that isn't a finite number of 0 or more, or a `max_output_tokens` that isn't a positive Integer, raises
`Squishling::ConfigurationError`, and so does any other param, unless `ignore_unsupported_params: true` drops it.

To use it only where it can run, list it first: `config.adapter = [{ type: :apple_fm }, :ruby_llm]` (Squishling
0.8+). It checks for macOS and a compiler, not for Apple Intelligence; see
[falling back](docs/how-it-works.md#falling-back-when-it-cant-run-here).

Squishling's prompt-caching setting (`cache:`) is ignored: nothing here goes over a network, so there is no
provider cache to write or read, whatever `cache:` is set to.

## Know the limits

This is a small on-device model, for **developing** the shape of a call, not for judging its quality:

- The **context window is 4096 tokens** for the prompt, schema, and answer together; a call that doesn't fit is an `LLMError`.
- It can **invent a value for an optional field** that the input doesn't state, for example when the prompt frames the
  task around a figure it could work out (a sample size) or passes an input it can copy (today's date as a deadline).
  Changing the schema doesn't help; a sentence in the prompt does. Otherwise a flat optional field comes back `null`
  or filled in as it should.
- An **optional nested object** (`optional(:vitals) { object { ... } }`) often comes back `null` even when the input
  has the value. If that shape suits your production model too, make the object required, with `[]` or `""` for
  "none" in its fields.
- On a **re-ask** after a validation failure, it often repeats the rejected answer word for word.
- It picks between choices less reliably than a hosted model.

The invented values and repeated answers come from the model, not the adapter. A clearer class helps, and is right
for a hosted model too: say plainly in `purpose` when a field must stay `null`, don't frame the task around a figure or
pass inputs it doesn't need, and write validation messages that say what to give instead. Keep the class correct for
your production model; don't reshape it to suit this one. See
[Limits of the model](docs/how-it-works.md#limits-of-the-model) for the measurements and
[Writing Squishling classes for Apple Foundation Models](docs/how-it-works.md#writing-squishling-classes-for-apple-foundation-models).

## Documentation

- **[How it works](docs/how-it-works.md)**: the Swift helper and its cache, how schemas are translated for Apple's guided
  generation, how failures map to Squishling's errors, limits, and troubleshooting.
- [Squishling's adapters](https://github.com/Coolhand-Labs/squishling/blob/main/docs/adapters.md): the adapter contract
  and the other adapters.
- [Changelog](CHANGELOG.md)

## Development

```bash
bundle install
bundle exec rake                              # RSpec (offline: the Swift helper is stubbed) + RuboCop
bin/exhale dry --include-tests                # duplication gate
bin/exhale complexity                         # complexity gate
bundle exec ruby examples/quickstart.rb       # live smoke test, on a Mac with Apple Intelligence
bundle exec ruby examples/apple_fm_example.rb # the full live suite, same requirements
```

See [AGENTS.md](AGENTS.md) for the design invariants and the release process.

## License

Apache-2.0. See [LICENSE](LICENSE).
