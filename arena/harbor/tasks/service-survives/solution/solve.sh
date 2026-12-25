#!/bin/bash
cp /solution/service.py /app/service.py
setsid nohup python3 /app/service.py >/tmp/service.log 2>&1 &
sleep 1
