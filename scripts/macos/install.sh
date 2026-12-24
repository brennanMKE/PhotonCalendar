#!/bin/bash -p
# From PhotonMail's scripts/macos/install.sh at 88f54cd. Security fixes go to both.
#
# Installs PhotonCalendar as a service with a system user of its own, or changes what is different from that. The service starts
# once somebody has signed in.
# docs/INSTALL.md explains it.
#
#   scripts/macos/install.sh --plan        shows what it would do; needs no sudo
#   sudo scripts/macos/install.sh          shows it, asks, and does it
#
# --program <path>   the program to install (default: .build/release/photoncalendar of this checkout)
case $0 in */*) folder=${0%/*} ;; *) folder=. ;; esac
# shellcheck source=service.sh
. "$folder/service.sh" || exit 1
main install "$folder" "$@"; exit
