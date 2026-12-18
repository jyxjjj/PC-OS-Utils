#!/bin/bash

swiftc \
    -target arm64-apple-macosx27.3 \
    -swift-version 6 \
    -O \
    -gnone \
    -whole-module-optimization \
    -Xlinker -dead_strip \
    DeviceBattery.swift \
    -o DeviceBattery || exit $?

strip -S -x -T DeviceBattery
