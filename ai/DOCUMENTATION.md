# Documentation Quality Standard

## Purpose and authority

Documentation is a first-class deliverable. Users must be able to operate, configure, automate, troubleshoot and, where applicable, recover the software offline without reading its source. MUST denotes a requirement, SHOULD a recommendation, and MAY an option.

Read `docs/manpages/template.md` before writing or auditing manual pages. It is the authoritative minimum structure, not a length limit. Preserve its conventions, expand sections as needed, and omit only genuinely inapplicable sections. Never copy illustrative options, defaults, exit codes or configuration keys as facts. Do not modify the template unless requested. Maintain man pages under `docs/manpages/`.

## Discovery and evidence

Before writing, inspect entry points, argument parsers, dispatch, public APIs, configuration schemas, constants, environment access, filesystem and network operations, error paths, platform branches, tests, build/install procedures and existing specifications. Inventory public interfaces, including aliases and deprecated features. Existing documentation is not proof of behavior. Resolve discrepancies against implementation and tests; report uncertainty rather than inventing facts. Do not change implementation merely to match documentation without authorization.

## Depth and coverage

For every public feature, explain what it does, why and when to use it, syntax, accepted inputs, defaults, units, ranges, validation, interactions, precedence, output, side effects, failures, recovery, limitations and practical examples wherever applicable. Do not merely restate names or populate headings with generic prose. Scale length to complexity, not an arbitrary line count. Preserve accurate useful existing content.

Manual pages are authoritative offline references. Document all public commands, subcommands, options, operands, aliases, exit statuses, environment variables, files and configuration keys. Explain stdin/stdout/stderr, encoding, streaming, buffering, ordering, partial output, destructive operations, security, privacy, resource use, concurrency, signals, compatibility and stability where relevant. Split large interfaces into related manual pages using appropriate section numbers (1 commands, 3 libraries, 5 formats, 7 overviews, 8 administration). Cross-reference installed pages by name and section.

Configuration documentation must cover types, defaults, accepted values, validation, discovery, merging, precedence, permissions, reload and migration. Provide valid examples. For machine-readable interfaces document fields, types, nullability, framing, encoding, schema versions, ordering, diagnostics separation, termination and partial failure. Distinguish stable contracts from experimental details.

## Command-line help

Every user-facing executable MUST support `-h` and `--help` unless established compatibility prevents it. Provide contextual help for every public subcommand. Help is a concise operational reference, not a substitute for the manual.

Include a meaningful description, accurate usage alternatives, required and optional operands, subcommands, all public options in their applicable scope, short/long names, value placeholders, accepted values, units, important defaults, repetition, restrictions, practical examples and offline manual references. Group options by purpose for complex commands. Explain behavior rather than echoing option names. Include exit statuses when useful for scripting. Clearly distinguish global and local options and where they may appear. Do not hide essential information behind extended help.

Explicit help should exit successfully on stdout without network access, configuration side effects or unrelated operations. Invalid usage should produce actionable stderr diagnostics and an appropriate failure status. Preserve established compatibility contracts. Help must work in plain text, when redirected, and on narrow terminals; avoid reliance on ANSI styling. Prefer wrapping descriptions over truncation. See `docs/documentation/CLI-HELP.md` for an illustrative format.

## Examples and troubleshooting

Provide realistic examples with explanations of expected effects and prerequisites. Cover common workflows and applicable advanced use, stdin, pipelines, structured output, automation, batch operations, configuration overrides, quoting paths, dash-prefixed operands and recovery. Examples should run as written except clearly identified placeholders. Warn before destructive examples. Do not add examples merely to meet a quota.

For significant errors document actual diagnostic text or identifier where stable, causes, concrete diagnostic commands, corrective action, exit status, retry safety, partial state and cleanup. Avoid generic advice such as “check your configuration” without explaining how. Recovery procedures must identify prerequisites and risks.

## Discoverability and accessibility

Describe problems users are trying to solve as well as feature names. Include common synonyms and abbreviations naturally to support full-text and fuzzy searching. Define unfamiliar terms. Use meaningful headings and plain language. Essential information must remain available without external websites, images, JavaScript or color.

## Diagrams and visual explanations

Use ASCII diagrams whenever they materially improve comprehension: architecture, data flow, process trees, filesystem layouts, memory and binary layouts, precedence, state machines, decision trees, network topology, protocols, boot sequences, dependencies, timing and error propagation. Use fenced plain-text blocks, portable ASCII, clear labels, directional arrows, legends, units, offsets and byte order as appropriate. Target 80 columns where practical. Explain diagrams in accompanying prose and verify them against implementation. Charts must distinguish measured, estimated, theoretical and illustrative data; never invent benchmark results. Rich graphical diagrams may supplement but not replace essential plain-text information. See `docs/documentation/DIAGRAMS.md`.

## Maintenance and verification

Every change affecting public behavior must update relevant help, manuals and guides in the same task. This includes defaults, flags, configuration, output schemas, exit statuses, paths, dependencies, platforms, security and limitations.

Before completion:

1. Compare the interface inventory against help and manuals.
2. Verify defaults, accepted values, configuration keys and exit paths against source.
3. Build and run the program where possible; inspect top-level and every subcommand help.
4. Execute representative examples safely; verify failure cases and output streams.
5. Check rendering, cross-references, diagrams and offline usefulness.
6. Review as an unfamiliar user; identify missing behavior and contradictions.
7. Add automated consistency checks where practical (shared CLI metadata, snapshots, interface coverage and example tests).
8. Report evidence, unresolved discrepancies and any checks that could not run.

## Definition of done

All public functionality is covered; applicable template sections are substantive; examples are useful; defaults, constraints, interactions, side effects, failure and recovery behavior are explained; help and manuals agree with implementation; no placeholders remain; verification is performed or limitations explicitly reported. A successful build alone is insufficient. Any fabricated behavior, missing public option, incorrect default or missing critical destructive-operation warning is a blocking defect.
