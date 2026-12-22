# SPDX-License-Identifier: GPL-2.0
"""readloop.py SIZE: os.read() of SIZE bytes from the standard input until its
end. Python makes a new object for what every call returns."""
import os
import sys


def loop(size):
    while os.read(0, size):
        pass


loop(int(sys.argv[1]))
