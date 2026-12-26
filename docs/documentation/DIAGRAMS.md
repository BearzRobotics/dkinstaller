# ASCII diagram reference

All examples below are illustrative, not claims about any project.

## Data flow

```text
Input --> Parser --> Validator --> Output
                        |
                        +--> Diagnostics (stderr)
```

## Configuration precedence

```text
Highest:  CLI options
              |
          Environment
              |
          User config
              |
          System config
              |
Lowest:   Defaults
```

## Binary layout

```text
Offset  Size       Field
0x00    4 bytes    Magic
0x04    2 bytes    Version
0x06    2 bytes    Flags
0x08    variable   Payload
```

## Troubleshooting

```text
Executable found?
  |-- No  --> Check installation and PATH.
  `-- Yes --> Executable permission present?
               |-- No  --> Inspect permissions.
               `-- Yes --> Inspect diagnostics.
```

## IPC sequence

```text
Client             Helper
  |--- Request ----->|
  |<-- Response -----|
```

## Resource chart

```text
Illustrative memory usage (not measured)
Streaming |####        | 20 MiB
Buffered  |############| 60 MiB
Scale: # = 5 MiB
```

Keep diagrams accurate, labeled, portable and readable in plain text. Include prose explaining their meaning. Do not invent measurements or architectural guarantees.
