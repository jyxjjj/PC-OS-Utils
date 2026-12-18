#!/bin/bash

if [ ! -d ~/Downloads/TokenOverlay ]; then
    echo "Folder ~/Downloads/TokenOverlay not found, Please create it first."
    exit 1
fi
if [ "$(pwd)" != "$HOME/Downloads/TokenOverlay" ]; then
    echo "Current working directory is not ~/Downloads/TokenOverlay."
    echo "Please navigate to ~/Downloads/TokenOverlay and run this script again."
    exit 1
fi

swiftc \
    -target arm64-apple-macosx27.3 \
    -swift-version 6 \
    -warnings-as-errors \
    -O \
    -gnone \
    -whole-module-optimization \
    -Xlinker -dead_strip \
    "$HOME/Downloads/TokenOverlay/main.swift" \
    -o "$HOME/Downloads/TokenOverlay/TokenOverlay" || exit $?

strip -S -x -T "$HOME/Downloads/TokenOverlay/TokenOverlay"
