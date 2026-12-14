# CLI help reference

Illustrative only: replace every option, value and behavior with verified project facts.

```text
program - Process and transform input files.

USAGE:
    program [OPTIONS] FILE...
    program [OPTIONS] -

ARGUMENTS:
    FILE...                  Input files; use '-' for standard input.

OUTPUT OPTIONS:
    -o, --output FILE        Write results to FILE.
                             Default: standard output.
    -f, --format FORMAT      Select output representation.
                             Values: text, json, csv
                             Default: text
        --pretty             Indent JSON; requires --format=json.

GENERAL OPTIONS:
    -h, --help               Display help and exit.
    -V, --version            Display version and exit.

EXAMPLES:
    Produce JSON:  program --format=json input.txt
    Read stdin:    cat input.txt | program -

DOCUMENTATION:
    man program
```

For subcommands, list their purpose in top-level help and provide complete contextual usage in `program COMMAND --help`. Test both help aliases, output streams, exit status, invalid usage, narrow terminals and redirected output. Verify option coverage against the parser. Shared metadata may generate help and option reference fragments, but narrative manuals still require deliberate writing.
