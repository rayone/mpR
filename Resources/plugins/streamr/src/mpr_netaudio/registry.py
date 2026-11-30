from __future__ import annotations


from mpr_netaudio.backends.airplay import AirPlayBackend
from mpr_netaudio.backends.cast import CastBackend
from mpr_netaudio.backends.dlna import DlnaBackend
from mpr_netaudio.backends.heos import HeosBackend
from mpr_netaudio.model import AIRPLAY, CAST, DLNA, HEOS, OutputBackend


BACKENDS: dict[str, type[OutputBackend]] = {
    AIRPLAY: AirPlayBackend,
    DLNA: DlnaBackend,
    CAST: CastBackend,
    HEOS: HeosBackend,
}
