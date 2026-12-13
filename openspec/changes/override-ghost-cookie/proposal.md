# Override the Ghost Cookie preset for direct downloads

## Why

Ghost Downloader 4.6.6 merges its GUI header preset into CLI submissions. The adapter currently refuses protected direct downloads when the selected preset carries a nonempty `Cookie`. This blocks protected downloads such as GHCR bottles with Ghost's default preset.

## What Changes

The adapter sends one empty value to `ghd add` under the exact key spelling of a single valid preset Cookie, whether the preset value is empty or nonempty. Ghost merges headers by exact key, so a lowercase `cookie` preset is covered by `--header 'cookie:'`. The override applies to the individual task.

Malformed or untrusted configuration, duplicate keys, and unsafe preset fields such as `Authorization` or proxy authentication still block protected direct downloads. Caller-supplied Cookie, Range and conditional headers still cause rejection before `ghd add`. The adapter keeps preset values out of command arguments and logs.

The override uses the selected preset on disk. If the running GUI has a different preset, its Cookie key may differ from the key used for the override.
