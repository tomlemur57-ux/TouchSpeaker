#!/bin/sh
# Open the dashboard in Terminal from Finder.
touchspeaker_root=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd) || exit 1
/bin/sh "$touchspeaker_root/touchspeaker" "$@"
touchspeaker_status=$?
if [ "$touchspeaker_status" -ne 0 ] && [ -t 0 ]; then
    printf '\nPress Return to close this window. '
    IFS= read -r touchspeaker_answer
fi
exit "$touchspeaker_status"
