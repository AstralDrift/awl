#!/bin/sh
sed -i 's/lines = f.read().split("\\n")/lines = f.read().splitlines()/' shop/csvutil.py
