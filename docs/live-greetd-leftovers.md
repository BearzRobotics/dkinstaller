# Live-desktop login settings left in an installed system

Noted 2026-11-25, from reading the code (main at b701109, version 0.0.6; `src/plan.zig`). **Not tested:** no
install was run to check any of this.

> **Update 2026-12-05:** the installer no longer writes its own `/etc/issue` (rc.6); it copies the image's
> `/etc/dkinstaller/target-issue` when there is one (rc.8). Step 3 under "Suggested change" and the `/etc/issue` rows below no longer apply.
> The rest of this note is as it was written.

## What a dkbuild desktop live image sets up

For an image with `login = "greetd"` and `autologin` (dkde, dkde-devel), dkbuild's `src/image.zig` writes:

- an `[initial_session]` section in `/etc/greetd/config.toml`: the first session after boot starts as the live
  user without a login;
- when a user has an empty password, `/etc/pam.d/greetd`, a copy of the package's file with `nullok`;
- the image's `issue` text as `/etc/issue` (dkde-devel's tells how to log in to the live system).

## What the installer does with them

It copies the live system, then:

- removes the live user (`userdel -R <target> -r <live user>`), **unless the chosen user name is the live
  user's name**;
- removes `--autologin <live user>` from `/etc/dinit.d/tty1`.

No handling of the greetd configuration, `/etc/pam.d/greetd` or `/etc/issue` was found in `src/`.

## What that is expected to leave behind

| Case | Expected result |
|---|---|
| Another user name (the usual case) | `[initial_session]` still names the removed live user. What greetd does then (shows the login screen, logs an error, or fails to start) has not been tested. |
| The chosen user name is the live user's (for example `live`) | `[initial_session]` names an account that still exists, now with a password: **the installed system would probably start that user's session after boot without asking for it.** |
| Both | `nullok` stays in `/etc/pam.d/greetd` (an account with an empty password could sign in), and `/etc/issue` keeps the live system's login instructions. |

## Suggested change

In the same part of the plan as the tty1 step, when `<target>/etc/greetd/config.toml` exists:

1. delete the `[initial_session]` section;
2. delete `<target>/etc/pam.d/greetd`, so that the package's `/usr/lib/pam.d/greetd` applies (check first that it
   is the image's copy);
3. put back the distribution's `/etc/issue` (or remove the live text).

Then install from a dkde-devel ISO, in both cases above, and check what the first boot does.
