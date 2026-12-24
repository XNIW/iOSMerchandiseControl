#!/usr/bin/env python3
"""Check tracked sources without logging credentials or matched lines."""
import collections
import hashlib
import subprocess
import sys

# Narrow exceptions for existing redaction tests, a token lookup and the
# predecessor project URL assertion. Each hash binds a path and a full line.
REVIEWED = {
    'b9070c07eb79396e540ed7ba3e2f5e58a301f43d5f11641e20660f3cbc19dc9a',  # ios-t17-predecessor-package.py
    '85b4c5125021233e99ba9c7faa80025ad516863fe5604b9c743026711ffe6249',  # ProductImageAPIClientTests.swift
    '82e77ce19910955bd86417e4e71753bb40d1ecec7e86f933cadd4861213bf6bc',  # SupabaseSyncEventDebugViewModelTests.swift
    'f8b45f6ec02a3391c3f20ef94c60e9f96ba8aa1a8ad1053cb4e62eb49622dc41',  # SyncEventLiveRecorderTests.swift
    '36b7f1ec854c271e99d384dada3cbd8ff980108a08ec675de87864a25e8d16f2',  # SyncEventOutboxStateTests.swift
    '5b6c2479f4e3c62530cea315fc99908dd87417804ce5128e2974fd639af12d2c',  # SyncEventRecordingTests.swift
    '06295a50be174b189f2f52036af809e28650bc26cb089ba205ce2459f5403f92',  # ios.sh
    '75313978d65c1c6e95033d08163645dfbcab79f922acd3028bb7e901bfc03be2',  # task131_scans.py
    '62a9eb78116548e951f9df5c679decee2cba2b26d819da3457a3e6ba0146d608',  # task131_scans.py
    '02072b2ce6bd1e0a33e1412942368c2a2fe218f8af14b46cf3547e3e4bfdb530',  # task131_scans.py
    '6a8adc6a91ab66412327274ef5e23e79eb9ffc3515a879c35eef9219940f7714',  # task131_scans.py
    'cbf1d754f3ed7b7f23a13cd968370ca758a52258fa622bf112cb54e84bdfece9',  # task131_scans.py
    'cf9d4c4a4e2227cc3b98f64c4a9b941e56a437a92955ad4f211156c184ebb998',  # task131_scans.py
    '973a5543b41060fe4f88a0896d1e6944743716faee20a8eef0c5ac44a3705bcb',  # task131_scans.py
    '4bcb3ea2c9317969cf3100363d24fe5b7354caf07c7833cfa667a0af21b5e26d',  # task131_scans.py
}


def check(patterns):
    if not patterns.strip():
        raise ValueError('Missing credential patterns')
    result = subprocess.run(
        ['git', 'grep', '--no-color', '-I', '-z', '-E', '-f', '-', '--', 'iOSMerchandiseControl*',
         '.github', 'Vendor', 'Vendor 2', 'tools', 'contracts', 'scripts', 'tests'],
        input=patterns, stdout=subprocess.PIPE)
    if result.returncode == 1:
        return
    result.check_returncode()
    remaining = set(REVIEWED)
    hits = collections.Counter()
    records = result.stdout
    while records:
        path, records = records.split(b'\0', 1)
        line, records = records.split(b'\n', 1)
        key = hashlib.sha256(path + b'\0' + line).hexdigest()
        if key in remaining:
            remaining.remove(key)
        else:
            hits[path] += 1
    if hits:
        sys.exit(f'Credential scan failed in {len(hits)} tracked file(s)')


if __name__ == '__main__':
    check(sys.stdin.buffer.read())
