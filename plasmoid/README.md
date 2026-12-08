# keeper — Plasma widget

A small KDE Plasma 6 widget for the panel or the desktop. It shows, at a glance, whether keeper is
doing its job on this machine and whether the guardian (the [watch](../docs/engines/watch.md)) is
happy with every host.

- **The icon** carries a coloured dot: the worst colour of every job on this host and of the watch
  (any red is red, any yellow is yellow). It pulses while a job is running, and the widget asks for
  attention when something is red.
- **The tooltip** lists the jobs that are not green.
- **The popup** shows the watch's verdict ("All good", or its problems, and when it last checked),
  then every job of this host with its colour, when it last succeeded, its `max_age` and its last
  message — and a ▶ button that starts the job now.

It reads keeper's `status.json` every 30 seconds and computes the ages itself, so a keeper
that has stopped running entirely still turns red. It needs no root rights: the ▶ button only
starts `keeper@<job>.service`, which the polkit rule written by `keeper install` allows for the
`user` of the config.

## Requirements

- KDE Plasma 6 (`kpackagetool6`).
- keeper installed with `sudo keeper install` on this machine (for `status.json` and the polkit
  rule), with the top-level `user` of `keeper.toml` set to the desktop user.
- Optional: a `[push]` section and a watch host, for the upper box.

## Installing

From the repository:

```sh
scripts/widget.sh          # installs, or updates if already installed
systemctl --user restart plasma-plasmashell
```

Then right-click the panel → *Add Widgets…* → search for **keeper**.

## Settings

Right-click the widget → *Configure keeper…*:

| Setting | Default | Meaning |
|---|---|---|
| State directory | `/var/lib/keeper` | The `state_dir` of `keeper.toml`: `status.json` and the watch's heartbeat are read from there. |
| Snapshots folder | empty | The folder the *Snapshots* button opens in the file manager (the `dest` of your btrfs jobs). Empty hides the button. |
| Status page | empty | The address of the watch's status page, opened by the *Status page* button. Empty hides the button. |
| Watch silent after | 45 min | After how long without news the watch box turns red. Three times the watch's `every` fits well. |

A host that neither pushes its status to a watch nor is the watch itself has no heartbeat to wait
for: the watch box is hidden and does not affect the colour of the icon.

## Troubleshooting

- **"cannot read /var/lib/keeper/status.json"** — keeper has not been installed or has not run yet
  on this machine (`sudo keeper install`).
- **▶ does nothing / shows "Access denied"** — the polkit rule is missing or names another user:
  check the top-level `user` in `keeper.toml` and run `sudo keeper install` again.
- **The watch box says "no news from … for 2h"** — the heartbeat arrives with this host's pushes.
  Either this host cannot push (see the push troubleshooting in
  [watch.md](../docs/engines/watch.md#troubleshooting)), or the watch host is down.
