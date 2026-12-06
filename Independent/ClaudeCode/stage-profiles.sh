#!/bin/sh
set -eu
stage=$1
identifier=$2
module=$3
profiles="$stage/var/jb/etc/profile.d"
fish="$stage/var/jb/usr/share/fish/vendor_conf.d"
mkdir -p "$profiles" "$fish"
templates=$(dirname "$0")
sed -e "s|@BUNDLE_ID@|$identifier|g" -e "s|@MODULE@|$module|g" "$templates/login.sh.in" > "$profiles/$identifier-claude.sh"
sed -e "s|@BUNDLE_ID@|$identifier|g" -e "s|@MODULE@|$module|g" "$templates/login.fish.in" > "$fish/$identifier-claude.fish"
