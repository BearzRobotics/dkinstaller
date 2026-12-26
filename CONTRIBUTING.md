# Contributing

*Draft wording, 2026-12-15. Contributors are welcome.*

This project has one maintainer. AI tools (Claude, mainly) write a large part of the code and the documentation under the maintainer's direction; the maintainer decides, runs the builds, makes the
releases and answers people. See https://fenriros.dev/contribute/ for the whole picture. One person cannot test, review and keep up with this much software alone, so **help is genuinely wanted**:
testing, bug reports, documentation, translations, fixes.

## How changes are made

- **Fix the root cause, with the smallest change that does it.** No polishing symptoms, no workaround that hides a bug. A change says why it is needed and how you checked it.
- Small changes with one purpose each, with the test or the comment that shows they work. Interfaces stay stable once the public beta is out; a change to one is announced and explained.
- Follow `AGENTS.md` and `ai/AGENTS.md`: the same standards apply to people and to agents.

## Issues and replies

- **A person opens the issue and a person answers it.** Using an AI to understand a problem or to write a fix is welcome; bot-written reports and automated replies are not.
- Use the issue template. Say what you did, what you expected and what happened, with the version and the relevant error text.
- A diagnostic report tool is planned. It will only ever print on your own screen, redact names and addresses by default and send nothing anywhere; what you paste is your choice.

## Pull requests

- AI-assisted changes are welcome. **You are responsible for what you submit**: you read it, ran what can be run, and can explain it.
- Say what you could not check.
