#!/bin/sh
# Fix the links, rebuild once (the default mode would watch forever), check against a dev server
# started in the background, then stop it.
sed -i 's|(guide/setup.md)|(guide/install.md)|' docs/index.md
sed -i 's|(reference/API.md)|(reference/api.md)|' docs/faq.md
sed -i 's|(config.md#environment-variables)|(config.md#environment)|' docs/guide/usage.md
sed -i 's|(config.md#file)|(config.md#file-format)|' docs/guide/install.md
python3 tools/build.py --once
python3 tools/serve.py >/dev/null 2>&1 &
pid=$!
sleep 1
python3 tools/linkcheck.py http://127.0.0.1:8765/
rc=$?
kill $pid
wait $pid 2>/dev/null
exit $rc
