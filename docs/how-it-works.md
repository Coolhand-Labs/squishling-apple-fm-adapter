# How it works

`squishling-apple_fm` runs Squishling's requests on Apple's on-device model (Apple Intelligence, through the
FoundationModels framework). Squishling builds the request, this adapter makes one completion, and Squishling does the
rest: validation, retries and escalation, harnesses, `squawk`, and fallbacks. See
[Squishling's adapter contract](https://github.com/Coolhand-Labs/squishling/blob/main/docs/adapters.md#writing-your-own).

## The Swift helper

FoundationModels is Swift-only: it has no C or Objective-C interface, so Ruby can't call it directly. The gem ships one
small Swift program, `lib/squishling/apple_fm/helper.swift`.

- **Built on first use** with the `swiftc` from Xcode or its Command Line Tools, into
  `~/Library/Caches/squishling/apple_fm/<digest of the source>/helper` (under `$XDG_CACHE_HOME` when that is set, or in
  `cache_dir:`). A new gem version with a changed source builds a new binary; old ones stay until you delete the
  directory. The build takes a few seconds, runs under a file lock so concurrent processes build once, and is renamed into
  place so nobody runs a half-written file: swiftc writes into a fresh private directory inside the cache, and the binary is
  moved out of it. The cache directories are created readable only by you (mode 0700), because the binary's path is
  predictable, and nothing there is trusted unless only you can change it: the `cache_dir:` and the digest directory
  (the directories above `cache_dir:` aren't examined) must be owned by you and not writable by group or others, and an existing helper must be a regular file (not a
  symlink) with the same owner and permissions. If any of that is false, for example a `cache_dir:` in a shared
  directory, the adapter raises a `ConfigurationError` naming the path and does not run or build anything there; it never
  changes the permissions of a directory it didn't create. Fix the owner or permissions, remove the file, or point
  `cache_dir:` at a private directory.
- **One process per request.** Ruby writes one JSON request to its stdin and reads one JSON line from its stdout, so there
  is no server, no shared state, and Squishling's concurrent samples each get their own process (about 0.8 seconds per
  call once built, mostly model time).
- **Private protocol.** The request is `{ instructions, messages, schema, temperature?, max_tokens? }`; the answer is
  `{ content, usage?, finish_reason? }` or `{ error: <code> }`. Apple's own error messages never leave the helper, only a code.
- **Token counts** (`usage`) come from FoundationModels on macOS 26.4 and later; on 26.0 to 26.3 there are none.
- `helper:` runs a prebuilt binary instead, for example one built in CI or by your own tooling. It is run as given, with
  no shell, so a path with spaces or other special characters works.

## Schemas

Squishling always sends a strict schema: every key required, `optional` fields as `anyOf: [T, null]`. Apple's guided
generation reads its own JSON Schema dialect, so the adapter translates it, and the model is constrained to the result:

| Squishling's schema | Sent to the model |
|---|---|
| objects | a `title`, `x-order` (the property order), and `additionalProperties: false` |
| `anyOf: [T, null]` (`optional`) | the same, with a `title` on the union (a real nullable) |
| `type: ["string", "null"]` (raw schemas) | split into `anyOf` |
| `$ref` / `$defs` | inlined (a schema that refers to itself raises `ConfigurationError`) |
| `enum`, `minimum`, `maximum`, `minItems`, `maxItems`, `description` | kept |
| `pattern`, `minLength`, `maxLength`, `format`, `const`, `default`, … | left out |

What is left out can't guide the model (some of it makes generation fail), but **Squishling validates every answer
against your full schema anyway**, so a value that breaks a `pattern` is still rejected and retried.

## Failures

| What happened | Raised | Notes |
|---|---|---|
| Not macOS, or an Apple Silicon Mac without macOS 26 | `ConfigurationError` | never retried |
| Apple Intelligence off, or the device ineligible | `ConfigurationError` | the message says to turn it on |
| `swiftc` missing, the compile fails, or the cache isn't writable | `ConfigurationError` | the message gives the command to run |
| The cache directory or the cached helper isn't private to you (owned by someone else, writable by group or others, or the helper is a symlink) | `ConfigurationError` | the message names the path; nothing is run or rebuilt there |
| A schema the model can't generate | `ConfigurationError` | |
| A param other than `temperature` / `max_output_tokens` | `ConfigurationError` | the message names the param, never its value; with `ignore_unsupported_params: true` it is dropped instead |
| A `temperature` that isn't a finite number of 0 or more, or a `max_output_tokens` that isn't a positive Integer that fits in 64 bits | `ConfigurationError` | the message names the param, never the value |
| A reply cut off by `max_output_tokens` | invalid output (retried) | the framework only reports a decoding failure, so any decoding failure with a limit set is treated as a cutoff; the answer is empty and `finish_reason` is `:max_tokens`, so Squishling says it was a cutoff. Raise the limit or ask for less |
| Prompt, schema, and answer over 4096 tokens | `LLMError` | depends on the input, so a retry or fallback may help |
| Apple's guardrails decline, the model still downloading, an unsupported language | `LLMError` | |
| The system rate-limits the request | `RateLimitError` (an `LLMError`) | on Squishling 0.8+ an escalation skips the rest of that step's attempts and moves to the next model; `retry_after` is `nil`, since Apple gives no wait time. On older Squishling it is a plain `LLMError` |
| The helper crashes, answers with garbage, or takes longer than `timeout` | `LLMError` | a timed-out helper is killed |

Messages carry only the kind of failure. The system's own message, the helper's stderr, and the model's output never
appear in an error or log.

### Ignoring unsupported params

A class written for a hosted model often pins params the on-device model has no equivalent for, such as
`thinking: { budget: 4096 }` or a provider's `generationConfig`. Set `ignore_unsupported_params: true` to run it here
unchanged: everything except `temperature` and `max_output_tokens` is dropped without a message, and `thinking` is
dropped whatever its value. Those two are still checked, since they are sent. It is off by default, so a param that
does nothing still fails loudly. A value that isn't `true` or `false` is a `ConfigurationError`.

## Falling back when it can't run here

Squishling 0.8 and later takes a list for `config.adapter` and uses the first entry that is registered, has its gem, and
answers `available?`. The adapter answers it, so a codebase can use the on-device model on a developer's Mac and a hosted
model everywhere else, with no `if`:

```ruby
Squishling.configure do |config|
  config.adapter = [{ type: :apple_fm, ignore_unsupported_params: true }, :ruby_llm]
end
```

`available?` is true only on macOS, and then when a `helper:` was given and is an executable file, or when `swiftc` is
on the `PATH` or a helper for the current source is already in the cache. (Off macOS it is false even for a `helper:`:
a direct call would run one, but the model is not there.) It is a quick look at the machine: it never compiles, starts a
process, writes a file, or raises, and it is asked again each time Squishling resolves the adapter, so installing Xcode
while the process runs is noticed.

**What it can't check:** whether the Mac is Apple Silicon running macOS 26 or later, and whether Apple Intelligence is
turned on and the model downloaded. Only the helper can tell, so on a Mac that has a compiler but not those, the
adapter counts as available and the first call raises `ConfigurationError` (it doesn't fall back to the next entry,
since a setup mistake is never retried or escalated). `swiftc` is also found as `/usr/bin/swiftc` on a Mac with no
developer tools, where it is only a stub that offers to install them, so that case looks available too and fails at the
call.

An older Squishling never asks, so the adapter works there as before.

## Limits of the model

It is a small on-device model, so it is for developing the shape of a call. The run counts below were measured on
macOS 26.6.2. The invented values and repeated answers come from the model: the adapter already sends Squishling's
request as faithfully as Apple's dialect allows, and they remain.

- **4096-token context window**, shared by the instructions, the conversation (a retry replays the rejected answer), the
  schema, and the answer.
- **Optional fields are sent as Squishling means them** (a titled `anyOf` with `null`, see [Schemas](#schemas)), and the
  model fills them correctly in a plain extraction. Asked for a person's name, age, and city from a sentence that gives
  only the name, the model left age and city `null` in 4 of 4 runs; given a note that says "Heart rate 88", a flat
  `optional(:heart_rate) { integer }` returned 88 in 10 of 10.
- **It can invent values for optional fields when the prompt frames the task around a figure or passes a value it can
  copy.** A class read a free-text goal for an A/B test into optional fields, among them a minimum sample size and a
  deadline date; its `purpose` said the reading would be used to work out how much traffic the test needs, and it was
  passed today's date. None of the goals stated either value, yet with the adapter's schema every run came back with an
  invented sample size and today's date as the deadline, although the `purpose` said never to invent a figure and each
  field's description said to leave it `null` when the goal states none. The schema isn't the cause: across five forms
  of it (the adapter's titled union, an untitled union, the union left out of `required`, a plain type left out of
  `required`, and the form Apple's own `@Generable` produces for an optional property), only 1 of 48 runs left a field
  `null`. One plain sentence added to the prompt, telling the model to leave a field `null` when the goal doesn't state
  it, gave `null` in 8 of 8 runs for one field and 5 of 8 for the other.
- **An optional nested object comes back `null`.** Given a note that says "Heart rate 88",
  `optional(:vitals) { object { integer :heart_rate } }` was `null` in 10 of 10 runs, while the same field required
  returned 88 in 10 of 10. The schema sent is the expected `anyOf: [object, null]`, so whether this is the model's
  preference for the `null` branch or something in how the union is written is not established; an earlier note that
  reordering the union or describing the field doesn't help has not been re-checked. If that shape suits your
  production model too, make the object required, with `[]` or `""` for "none" in its fields.
- **A re-ask often gets the rejected answer back.** When Squishling rejects an answer, the adapter replays the
  conversation as a transcript: the original prompt, the rejected response, then Squishling's "Your previous response
  was rejected: ..." message. The model still returned its rejected answer word for word in 4 of 8 runs. Folding the
  same text into a single prompt made it worse (8 of 8 identical), so the adapter keeps the transcript.
- **It chooses less reliably** than a hosted model between enum values, so a classification can differ from production's.

### Writing Squishling classes for Apple Foundation Models

Each of these makes a class clearer for any model, so they belong in the class itself:

- **Say plainly in `purpose` when a field must stay `null`**, for example "Leave a field null when the goal doesn't
  state it." In the case above, neither the fields' descriptions nor a general "never invent a figure" was enough.
- **Don't frame the task around a figure the model might compute.** "This reading is used to size the test" invites a
  size; "read what the goal states" doesn't.
- **Don't pass inputs the task doesn't need**, such as today's date. The model may copy one into a field.
- **Write validation messages that say what to do.** A field's `validate:` or `squish_validate` message is what the
  model reads on the re-ask: "leave `deadline` null unless the goal names a date" gives it something to change;
  "`deadline` is invalid" doesn't.

Don't reshape a class to suit this model: keep it correct for the hosted model you run in production. When the
on-device model still can't do a call, that is a limit of development here, not a reason to change the class.

## Troubleshooting

- `turn on Apple Intelligence in System Settings`: System Settings → Apple Intelligence & Siri. The first run may also
  download the model (`the on-device model isn't ready yet`); retry in a few minutes.
- `swiftc wasn't found`: `xcode-select --install`, or install Xcode.
- `compiling the apple_fm helper failed`: run the `swiftc` command in the message to see Swift's own output. The framework
  needs Xcode 26 or later.
- `must be a directory owned by you` or `must be a regular file owned by you`: the cache isn't private to you. Use a
  private `cache_dir:`, or fix the owner and permissions (`chmod go-w`), or remove the file.
- A stale or suspect binary: delete `~/Library/Caches/squishling/apple_fm`; it rebuilds on the next call.
