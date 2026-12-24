#!/bin/sh
# headless authorization-code login through the proxy; $1 user $2 proxy base $3 password
set -e
jar=/tmp/jar.$$; rm -f $jar
loc=$(curl -s -c $jar -b $jar -o /dev/null -w '%{redirect_url}' "$2/x")
page=$(curl -s -c $jar -b $jar "$loc")
action=$(printf '%s' "$page" | sed -n 's/.*action="\([^"]*\)".*/\1/p' | head -1 | sed 's/&amp;/\&/g')
cb=$(curl -s -c $jar -b $jar -o /dev/null -w '%{redirect_url}' -d "username=$1" -d "password=$3" "$action")
curl -s -c $jar -b $jar -L "$cb"
