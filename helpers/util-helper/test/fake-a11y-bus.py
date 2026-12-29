#!/usr/bin/env python3
"""Test fixture: owns org.a11y.Bus on the session bus and answers GetAddress.

usage: fake-a11y-bus.py <address-to-return>
Prints "ready" once the name is owned, then serves until killed."""
import sys

import dbus
import dbus.mainloop.glib
import dbus.service
from gi.repository import GLib


class A11yBus(dbus.service.Object):
    def __init__(self, bus, address):
        super().__init__(bus, "/org/a11y/bus")
        self.address = address

    @dbus.service.method("org.a11y.Bus", out_signature="s")
    def GetAddress(self):
        return self.address


def main():
    dbus.mainloop.glib.DBusGMainLoop(set_as_default=True)
    bus = dbus.SessionBus()
    A11yBus(bus, sys.argv[1] if len(sys.argv) > 1 else "")
    # Keep the BusName alive: dropping it releases the name again.
    bus_name = dbus.service.BusName("org.a11y.Bus", bus)
    print("ready", flush=True)
    GLib.MainLoop().run()
    del bus_name


if __name__ == "__main__":
    main()
