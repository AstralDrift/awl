#!/bin/sh
sed -i 's/^port = 80$/port = 8080/; s/^log_level = verbose$/log_level = info/' config.ini
