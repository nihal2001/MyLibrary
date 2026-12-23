#!/bin/sh
# Compiles the goal logic on its own and checks it on this Mac.
set -e
cd "$(dirname "$0")"
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
swiftc -o "$out/goals" main.swift ../../MyLibrary/Goals/ReadingGoal.swift ../../MyLibrary/Goals/ChapterOutline.swift
"$out/goals"
