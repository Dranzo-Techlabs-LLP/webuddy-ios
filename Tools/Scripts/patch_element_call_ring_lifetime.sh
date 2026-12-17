#!/bin/sh
#
# Clariva: rings for 60 s instead of Element Call's 30 s.
#
# Element Call's caller hangs up when its ring's `lifetime` runs out, hard-coded to 30 s in the
# matrix-js-sdk bundled in it. On an iPhone answered from the Lock Screen, the call is only joined
# once Clariva is unlocked and opened, which often takes longer, so the caller gave up first. A
# phone call rings for about 60 s. The receiving apps also ring for the lifetime they're sent.
#
# Also waits at most 2 s for the sound Element Call plays on leaving. It only tells the app that the
# call is over once that sound has ended, which never happens if the phone's audio stalls: on Android
# a blank call screen stayed open.
#
# Runs on the Element Call bundle copied into the built app. Fails the build if Element Call no
# longer has the constant (e.g. after an update), so that it's looked at again.

set -e

ASSETS="$TARGET_BUILD_DIR/$WRAPPER_NAME/EmbeddedElementCall_EmbeddedElementCall.bundle/dist/assets"
ORIGINAL='sender_ts:Date.now(),lifetime:3e4'
PATCHED='sender_ts:Date.now(),lifetime:6e4'

if [ ! -d "$ASSETS" ]; then
    echo "error: Element Call isn't in the app yet at $ASSETS"
    exit 1
fi

FILES=$(grep -l -F -e "$ORIGINAL" -e "$PATCHED" "$ASSETS"/*.js || true)
if [ -z "$FILES" ]; then
    echo "error: Element Call's ring lifetime wasn't found; check Tools/Scripts/patch_element_call_ring_lifetime.sh"
    exit 1
fi

for FILE in $FILES; do
    sed -i '' "s/sender_ts:Date.now(),lifetime:3e4/sender_ts:Date.now(),lifetime:6e4/g" "$FILE"
    echo "Element Call rings for 60 s: $(basename "$FILE")"
done

LEAVE_ORIGINAL='await n;try{await t.api.transport.send(Ri.HangupCall,{})}'
LEAVE_PATCHED='await Promise.race([n,new Promise(e=>setTimeout(e,2e3))]);try{await t.api.transport.send(Ri.HangupCall,{})}'

FILES=$(grep -l -F -e "$LEAVE_ORIGINAL" -e "$LEAVE_PATCHED" "$ASSETS"/*.js || true)
if [ -z "$FILES" ]; then
    echo "error: Element Call's leave sound wasn't found; check Tools/Scripts/patch_element_call_ring_lifetime.sh"
    exit 1
fi

for FILE in $FILES; do
    # None of the characters in the pattern are special to sed, besides the dots and brackets.
    sed -i '' 's/await n;try{await t\.api\.transport\.send(Ri\.HangupCall,{})}/await Promise.race([n,new Promise(e=>setTimeout(e,2e3))]);try{await t.api.transport.send(Ri.HangupCall,{})}/g' "$FILE"
    echo "Element Call waits at most 2 s for its leave sound: $(basename "$FILE")"
done
