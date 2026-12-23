#!/bin/bash
# Original sfizz artwork (BSD-2-Clause), pinned. Run by XcodeGen before generating.
set -euo pipefail
d=$(mktemp -d)
git clone --filter=blob:none --no-checkout https://github.com/sfztools/sfizz-ui.git "$d"
git -C "$d" checkout 91e952e7ed140fa0499903a3bf3ef3611b2ac145 -- plugins/editor/resources LICENSE
mkdir -p Extension/Art
cp "$d"/plugins/editor/resources/{background,logo_orange}{,@2x}.png Extension/Art/
cp "$d/LICENSE" Extension/Art/sfizz-ui-LICENSE.txt
