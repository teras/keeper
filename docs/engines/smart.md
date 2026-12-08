# `engine = "smart"` — SMART health of every disk

Reads the SMART data of every disk the host sees (`smartctl --scan`) and reports the ones that are
failing, so that a dying disk reaches the watch — mail and Pushover — instead of a local mailbox
no one reads. One job per host is enough; it has no fields of its own. Needs `smartctl`
(smartmontools) 7.0 or newer, for its JSON output. A virtual machine has no SMART: leave the job out.

```toml
[[job]]
name   = "smart"
engine = "smart"
every  = "1h"
```

## What it checks

| | Result |
|---|---|
| The drive's own verdict (`smartctl -H`) failed | red |
| An attribute below its threshold now | red |
| Pending (197) or offline-uncorrectable (198) sectors | red |
| Reallocated sectors (5) or reported uncorrectable errors (187) rose | red |
| NVMe: media errors rose, spare below its threshold, a critical warning | red |
| The last self-test failed (an aborted one is not a failure) | red |
| CRC errors (199) rose: usually a cable or a connector | yellow |
| NVMe wear (`percentage_used`) 90% or more | yellow |
| A disk that cannot be read | yellow |

**Rises, not totals.** A counter that rose is reported for 7 days, then its new value becomes the
baseline. A disk with 5 old reallocated sectors that stay 5 is not a problem; the sixth is. The
first run takes every counter as it finds it. Disks are known by serial number, since `sdX` names
shift between boots.

**keeper does not run self-tests** — smartd does, and keeper reports their result. A schedule in
`/etc/smartd.conf`, for example a short test every Sunday at 02:00 and a long one on the 1st of the
month at 03:00:

```
DEVICESCAN -a -s (S/../../7/02|L/../01/./03)
```

On the watch's page the disks appear in the **disks** tab, under the space of the filesystems and
pools: host, device, model, serial, years powered on and what is wrong; a problem colours the tab.

A disk in standby is not woken up (`smartctl -n standby`): it is skipped until it is awake.
