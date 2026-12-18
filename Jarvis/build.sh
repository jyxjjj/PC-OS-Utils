#!/bin/bash
set -e

cd "$(dirname "$0")"

swiftc \
    -target arm64-apple-macosx27.3 \
    -swift-version 6 \
    -warnings-as-errors \
    -Xcc -Werror \
    -O \
    -gnone \
    -whole-module-optimization \
    -Xlinker -dead_strip \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker Info.plist \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __renderer -Xlinker Renderer.metal \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __recording -Xlinker Recording.metal \
    -import-objc-header Metrics.h \
    Renderer.swift Recording.swift main.swift \
    -o Jarvis

strip -S -x -T Jarvis
