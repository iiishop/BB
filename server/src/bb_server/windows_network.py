"""Windows IP Helper interface counters using the native 64-bit octet fields."""

import ctypes as ct
from functools import cache

# Widths and alignment follow Windows netioapi.h even when Python is 32-bit.
U8, U16, U32, U64 = ct.c_uint8, ct.c_uint16, ct.c_uint32, ct.c_uint64


class Guid(ct.Structure):
    _fields_ = [
        ("data1", U32),
        ("data2", U16),
        ("data3", U16),
        ("data4", U8 * 8),
    ]


class InterfaceRow(ct.Structure):
    _fields_ = [
        ("interface_luid", U64),
        ("interface_index", U32),
        ("interface_guid", Guid),
        ("alias", U16 * 257),
        ("description", U16 * 257),
        ("physical_address_length", U32),
        ("physical_address", U8 * 32),
        ("permanent_physical_address", U8 * 32),
        ("mtu", U32),
        ("type", U32),
        ("tunnel_type", U32),
        ("media_type", U32),
        ("physical_medium_type", U32),
        ("access_type", U32),
        ("direction_type", U32),
        ("interface_and_oper_status_flags", U8),
        ("oper_status", U32),
        ("admin_status", U32),
        ("media_connect_state", U32),
        ("network_guid", Guid),
        ("connection_type", U32),
        ("transmit_link_speed", U64),
        ("receive_link_speed", U64),
        ("in_octets", U64),
        ("in_unicast_packets", U64),
        ("in_non_unicast_packets", U64),
        ("in_discards", U64),
        ("in_errors", U64),
        ("in_unknown_protocols", U64),
        ("in_unicast_octets", U64),
        ("in_multicast_octets", U64),
        ("in_broadcast_octets", U64),
        ("out_octets", U64),
        ("out_unicast_packets", U64),
        ("out_non_unicast_packets", U64),
        ("out_discards", U64),
        ("out_errors", U64),
        ("out_unicast_octets", U64),
        ("out_multicast_octets", U64),
        ("out_broadcast_octets", U64),
        ("out_queue_length", U64),
    ]


class InterfaceTable(ct.Structure):
    _fields_ = [("num_entries", U32), ("table", InterfaceRow * 1)]


@cache
def _ip_helper():
    api = ct.WinDLL("iphlpapi.dll", winmode=0x00000800)  # LOAD_LIBRARY_SEARCH_SYSTEM32
    api.GetIfTable2.argtypes = [ct.POINTER(ct.POINTER(InterfaceTable))]
    api.GetIfTable2.restype = U32
    api.FreeMibTable.argtypes = [ct.c_void_p]
    api.FreeMibTable.restype = None
    return api


def interface_counters():
    api = _ip_helper()
    table = ct.POINTER(InterfaceTable)()
    result = api.GetIfTable2(ct.byref(table))
    if result:
        raise OSError(result, "Interface counters unavailable")
    try:
        count = table.contents.num_entries
        rows = (InterfaceRow * count).from_address(
            ct.addressof(table.contents) + InterfaceTable.table.offset
        )
        return {
            (row.interface_luid, row.interface_index): (row.in_octets, row.out_octets)
            for row in rows
        }
    finally:
        api.FreeMibTable(table)
