"""The cycle and the MSI loop against feeds that fail: what stays, what is
withdrawn, and that the loop goes on."""

import gzip
import http.client
import io
import json
import signal
import socket
import subprocess
import sys
import urllib.error
import urllib.request
from pathlib import Path

import pytest

from homemaps_traffic import main, matcher
from homemaps_traffic import traffictile as tt
from homemaps_traffic.matcher import Match

FIXTURES = Path(__file__).parent / "fixtures"
SOURCE = str(Path(__file__).parent.parent / "src")

TRAVEL_TIMES = "reistijden_meetgegevens.xml.gz"
SITES = "reistijden_configuratie_meetlocaties.xml.gz"
CLOSURES = "tijdelijke_verkeersmaatregelen_afsluitingen.xml.gz"


def _gzip(name: str) -> bytes:
    return gzip.compress((FIXTURES / name).read_bytes())


def _stamped(name: str, published: str) -> bytes:
    """The fixture as NDW would have made it at [published]."""
    xml = (FIXTURES / name).read_text()
    first = xml.index("<", xml.index("?>") + 2)
    end_of_root = xml.index(">", first) + 1
    stamped = (
        f"{xml[:end_of_root]}<publicationTime>{published}</publicationTime>{xml[end_of_root:]}"
    )
    return gzip.compress(stamped.encode())


def _ago(seconds: float) -> str:
    return (main.datetime.now(main.UTC) - main.timedelta(seconds=seconds)).isoformat()


def _closure_in_effect() -> bytes:
    """The closures with ACTIEF still running, whenever the test runs."""
    xml = (FIXTURES / "closures.xml").read_text()
    assert "2026-11-12T15:00:00Z" in xml
    return gzip.compress(xml.replace("2026-11-12T15:00:00Z", "2099-01-01T00:00:00Z").encode())


class Feeds:
    """Stands in for NDW: per file the content, or the error fetching raises."""

    def __init__(self):
        self.files: dict[str, bytes | Exception] = {
            TRAVEL_TIMES: _gzip("travel_times.xml"),
            SITES: _gzip("measurement_sites.xml"),
            CLOSURES: _gzip("closures.xml"),
        }
        self.fetched: list[str] = []

    def __call__(self, url: str) -> io.BytesIO:
        name = url.rsplit("/", 1)[-1]
        self.fetched.append(name)
        content = self.files.get(name, OSError("404"))
        if isinstance(content, Exception):
            raise content
        return io.BytesIO(content)


class FakeValhalla:
    def tileset(self) -> int:
        return 1

    def match(self, points, covered_only=False):
        # Every line lies on its own edge.
        return Match(((hash(tuple(points)) % 10_000, 1000.0, 1),), 1000.0)


class FakeTar:
    def __init__(self):
        self.records: dict[int, int] = {}

    def clear_all(self) -> None:
        self.records.clear()

    def update(self, new, previous):
        cleared = previous - new.keys()
        for graphid in cleared:
            del self.records[graphid]
        self.records.update(new)
        return len(new), len(cleared), 0


@pytest.fixture
def feeds(monkeypatch):
    feeds = Feeds()
    monkeypatch.setattr(main, "fetch", feeds)
    return feeds


def _importer(tmp_path, state, **options):
    tar = FakeTar()
    options = {"incidents": False, "planning_seconds": 0, "speed_limits": False} | options
    importer = main.Importer(
        tar, FakeValhalla(), tmp_path, "http://ndw", state, bridges=False, **options
    )
    return importer, tar


def test_cycle_writes_speeds_and_layer(tmp_path, feeds):
    state = main.State()
    importer, tar = _importer(tmp_path, state)
    importer.cycle()
    assert tar.records
    assert state.layer is not None
    assert 'feed_last_success_timestamp_seconds{feed="travel_times"}' in state.values
    assert state.values['feed_failures_total{feed="closures"}'] == 0


def test_closures_feed_down_keeps_speeds_and_earlier_closures(tmp_path, feeds):
    state = main.State()
    importer, tar = _importer(tmp_path, state)
    importer.cycle()
    before = dict(tar.records)
    measures = len(importer.measures)
    assert measures

    feeds.files[CLOSURES] = OSError("404")
    importer.cycle()
    # The cycle went through: the speeds are written, the closures stay.
    assert tar.records == before
    assert len(importer.measures) == measures
    assert state.values['feed_failures_total{feed="closures"}'] == 1

    # Not forever: once they are stale they go.
    importer.measures_fetched -= importer.stale_seconds + 1
    importer.cycle()
    assert importer.measures == []


def test_travel_times_down_keeps_closures_and_the_layer(tmp_path, feeds):
    feeds.files[CLOSURES] = _closure_in_effect()
    state = main.State()
    importer, tar = _importer(tmp_path, state)
    importer.cycle()
    before = dict(tar.records)
    closed = {graphid for graphid, value in before.items() if tt.is_closed(value)}
    assert closed and closed != before.keys()

    # Truncated: the cycle goes on with the travel times of the last good fetch.
    feeds.files[TRAVEL_TIMES] = _gzip("travel_times.xml")[:-20]
    importer.cycle()
    assert state.values['feed_failures_total{feed="travel_times"}'] == 1
    assert tar.records == before
    assert json.loads(state.layer[0])["speeds"] is True

    # Once those are stale the speeds go; the closures and the layer stay, and
    # the layer says that it has no speeds (no jams drawn is not no jams).
    importer.travel_times_fetched -= importer.stale_seconds + 1
    importer.cycle()
    assert tar.records.keys() == closed
    assert b'"closed"' in state.layer[0]
    assert json.loads(state.layer[0])["speeds"] is False
    assert state.values['feed_failures_total{feed="travel_times"}'] == 2

    # The MSI signs reassemble the layer; that does not bring the speeds back.
    state.set_part("msi", [])
    assert json.loads(state.layer[0])["speeds"] is False

    # And back once the feed is.
    feeds.files[TRAVEL_TIMES] = _gzip("travel_times.xml")
    importer.cycle()
    assert tar.records == before
    assert json.loads(state.layer[0])["speeds"] is True


def test_travel_times_down_from_the_start_says_so(tmp_path, feeds):
    feeds.files[TRAVEL_TIMES] = OSError("503")
    state = main.State()
    importer, _ = _importer(tmp_path, state)
    importer.cycle()
    assert json.loads(state.layer[0])["speeds"] is False


def test_a_cycle_that_breaks_off_leaves_no_stale_traffic(tmp_path, feeds, monkeypatch):
    state = main.State()
    importer, tar = _importer(tmp_path, state)
    importer.cycle()
    assert tar.records

    def broken(*_):
        raise RuntimeError("a bug")

    monkeypatch.setattr(main, "compute_speeds", broken)
    with pytest.raises(RuntimeError):
        importer.cycle()
    # Not stale yet: the last good cycle stays in effect.
    importer.expire()
    assert tar.records and state.layer is not None

    importer.tar_written -= importer.stale_seconds + 1
    importer.layer_set -= importer.stale_seconds + 1
    importer.expire()
    assert tar.records == {}
    assert state.layer is None


def test_planning_feed_comes_after_writing(tmp_path, feeds, monkeypatch):
    state = main.State()
    importer, tar = _importer(tmp_path, state, planning_seconds=3600)

    def broken(*_):
        raise RuntimeError("a bug")

    feeds.files[main.PLANNING] = _gzip("planning.xml")
    monkeypatch.setattr(main.maplayer, "planned_closures", broken)
    with pytest.raises(RuntimeError):
        importer.cycle()
    # Whatever the planning feed does, Valhalla has its speeds by then.
    assert tar.records


def test_planning_feed_that_fails_is_asked_for_again_next_cycle(tmp_path, feeds):
    state = main.State()
    importer, _ = _importer(tmp_path, state, planning_seconds=3600)
    importer.cycle()
    assert state.values['feed_failures_total{feed="planning"}'] == 1
    feeds.files[main.PLANNING] = _gzip("planning.xml")
    importer.cycle()
    assert state.planned is not None
    # And then once an hour again.
    importer.cycle()
    assert feeds.fetched.count(main.PLANNING) == 2


def test_an_old_closures_file_has_not_arrived(tmp_path, feeds):
    state = main.State()
    importer, _ = _importer(tmp_path, state)
    feeds.files[CLOSURES] = _stamped("closures.xml", _ago(60))
    importer.cycle()
    measures = len(importer.measures)
    assert measures
    assert state.values['feed_publication_time_missing{feed="closures"}'] == 0
    assert "closures_published_timestamp_seconds" in state.values

    # NDW's generator stands still but the file keeps coming: like a failed
    # fetch, the earlier measures stay until they are stale.
    feeds.files[CLOSURES] = _stamped("closures.xml", _ago(main.CLOSURES_STALE_SECONDS + 60))
    importer.cycle()
    assert state.values['feed_failures_total{feed="closures"}'] == 1
    assert len(importer.measures) == measures


def test_a_feed_without_publication_time_shows(tmp_path, feeds, caplog):
    state = main.State()
    importer, _ = _importer(tmp_path, state)
    importer.cycle()
    importer.cycle()
    assert state.values['feed_publication_time_missing{feed="travel_times"}'] == 1
    assert state.values['feed_publication_time_missing{feed="closures"}'] == 1
    # Said once, not every cycle.
    assert caplog.text.count("travel_times: no publicationTime") == 1


def test_fetch_tries_once_more(monkeypatch):
    answers: list = [ConnectionResetError(), io.BytesIO(b"feed")]
    waited = []

    def urlopen(request, timeout):
        answer = answers.pop(0)
        if isinstance(answer, Exception):
            raise answer
        return answer

    monkeypatch.setattr(main.urllib.request, "urlopen", urlopen)
    monkeypatch.setattr(main.time, "sleep", waited.append)
    assert main.fetch("http://ndw/feed.xml.gz").read() == b"feed"
    assert waited == [main.FETCH_RETRY_SECONDS]

    # Twice is enough, and a feed that is gone is not asked for again.
    answers[:] = [ConnectionResetError(), ConnectionResetError(), io.BytesIO(b"feed")]
    with pytest.raises(ConnectionResetError):
        main.fetch("http://ndw/feed.xml.gz")
    gone = urllib.error.HTTPError("http://ndw/feed.xml.gz", 404, "Not Found", {}, None)
    answers[:] = [gone, io.BytesIO(b"feed")]
    with pytest.raises(urllib.error.HTTPError):
        main.fetch("http://ndw/feed.xml.gz")
    assert len(answers) == 1


def test_sites_are_not_fetched_again_for_the_same_unknown_site(tmp_path, feeds):
    state = main.State()
    importer, _ = _importer(tmp_path, state, closures=False)
    importer.cycle()
    # SITE_D is measured but not in the configuration.
    assert importer.sites_unknown
    importer.cycle()
    importer.cycle()
    assert feeds.fetched.count(SITES) == 1

    importer.sites_fetched -= main.SITES_RETRY_SECONDS + 1
    importer.cycle()
    assert feeds.fetched.count(SITES) == 2


def test_sites_feed_down_does_not_fail_the_cycle(tmp_path, feeds):
    state = main.State()
    importer, _ = _importer(tmp_path, state, closures=False)
    feeds.files[SITES] = http.client.IncompleteRead(b"")
    importer.cycle()
    assert state.values['feed_failures_total{feed="measurement_sites"}'] == 1
    assert state.layer is not None


@pytest.mark.parametrize(
    "error",
    [http.client.IncompleteRead(b""), EOFError(), IndexError("damaged shapefile")],
)
def test_msi_loop_survives_whatever_a_feed_raises(feeds, error):
    state = main.State()
    signs = main.MsiSigns("http://ndw", state, 60)
    signs.locations = {"x": None}
    signs.locations_fetched = main.time.time()
    feeds.files[main.MSI_DISPLAYS] = error
    signs.once()
    assert state.values['feed_failures_total{feed="msi"}'] == 1


def test_msi_signs_without_locations_have_not_arrived(feeds):
    state = main.State()
    signs = main.MsiSigns("http://ndw", state, 60)
    # Neither file is there: the signs were never asked for.
    signs.once()
    assert state.values['feed_failures_total{feed="msi_locations"}'] == 1
    assert state.values['feed_failures_total{feed="msi"}'] == 1
    assert state.values['feed_last_success_timestamp_seconds{feed="msi"}'] == 0
    assert main.MSI_DISPLAYS not in feeds.fetched


def test_stale_msi_signs_are_withdrawn(feeds):
    state = main.State()
    state.set_part("cycle", [])
    state.set_part("msi", [{"type": "Feature"}])
    signs = main.MsiSigns("http://ndw", state, 60)
    signs.locations = {"x": None}
    signs.locations_fetched = main.time.time()
    signs.once()
    assert "msi" in state.parts
    signs.displays_fetched -= signs.stale_seconds + 1
    signs.once()
    assert "msi" not in state.parts
    assert state.layer is not None


def test_unreadable_record_is_skipped(tmp_path, feeds):
    damaged = (FIXTURES / "closures.xml").read_text().replace("52.", "x52.", 1)
    feeds.files[CLOSURES] = gzip.compress(damaged.encode())
    state = main.State()
    importer, _ = _importer(tmp_path, state)
    importer.cycle()
    assert state.values['feed_failures_total{feed="closures"}'] == 0


def test_healthz_reports_a_stalled_loop():
    state = main.State()
    state.beat("cycle", 60)
    server = main.start_metrics(state, 0)
    port = server.server_address[1]
    try:
        with urllib.request.urlopen(f"http://[::1]:{port}/healthz") as response:
            assert response.status == 200
        with urllib.request.urlopen(f"http://[::1]:{port}/metrics") as response:
            assert response.status == 200
        state.watched["cycle"] = (main.time.monotonic() - 61, 60)
        with pytest.raises(urllib.error.HTTPError) as caught:
            urllib.request.urlopen(f"http://[::1]:{port}/healthz")
        assert caught.value.code == 503
        assert b"cycle" in caught.value.read()
    finally:
        server.shutdown()


def test_an_old_feed_served_as_new_is_not_live_traffic(tmp_path, feeds):
    state = main.State()
    importer, tar = _importer(tmp_path, state, closures=False)
    feeds.files[TRAVEL_TIMES] = _stamped("travel_times.xml", _ago(0))
    importer.cycle()
    assert "travel_times_published_timestamp_seconds" in state.values
    assert tar.records

    feeds.files[TRAVEL_TIMES] = _stamped("travel_times.xml", "2026-01-01T00:00:00.123456789Z")
    importer.cycle()
    assert state.values['feed_failures_total{feed="travel_times"}'] == 1
    # Counted from the last file that was live.
    importer.travel_times_fetched -= importer.stale_seconds + 1
    importer.cycle()
    assert tar.records == {}


def test_stale_counts_from_when_the_travel_times_were_published(tmp_path, feeds):
    state = main.State()
    importer, tar = _importer(tmp_path, state, closures=False)
    feeds.files[TRAVEL_TIMES] = _stamped("travel_times.xml", _ago(importer.stale_seconds - 60))
    importer.cycle()
    assert tar.records

    feeds.files[TRAVEL_TIMES] = OSError("503")
    importer.travel_times_fetched -= 120
    importer.cycle()
    assert tar.records == {}


def test_a_site_valhalla_did_not_answer_for_is_matched_next_cycle(tmp_path, feeds):
    state = main.State()
    importer, tar = _importer(tmp_path, state, closures=False)
    answer = importer.valhalla.match

    def busy(points, covered_only=False):
        raise OSError("timed out")

    # Valhalla has just started on a new tileset.
    importer.valhalla.match = busy
    importer.cycle()
    assert not tar.records
    assert importer.sites_pending

    importer.valhalla.match = answer
    importer.cycle()
    assert tar.records
    assert importer.sites_pending == {}
    # Without the 100 MB configuration a second time.
    assert feeds.fetched.count(SITES) == 1


def test_a_silent_client_does_not_hold_its_thread(monkeypatch):
    monkeypatch.setattr(main, "CLIENT_TIMEOUT_SECONDS", 0.2)
    server = main.start_metrics(main.State(), 0)
    try:
        with socket.create_connection(("::1", server.server_address[1]), timeout=5) as client:
            # Nothing is sent: the server hangs up by itself.
            assert client.recv(1) == b""
    finally:
        server.shutdown()


def test_sigterm_stops_the_importer():
    # As process 1 in a container an unhandled SIGTERM would be ignored.
    code = (
        "import time; from homemaps_traffic import main; "
        "main.stop_on_sigterm(); print('ready', flush=True); time.sleep(30)"
    )
    process = subprocess.Popen(
        [sys.executable, "-c", code], stdout=subprocess.PIPE, env={"PYTHONPATH": SOURCE}
    )
    try:
        assert process.stdout.readline() == b"ready\n"
        process.send_signal(signal.SIGTERM)
        assert process.wait(timeout=10) == 0
    finally:
        process.kill()
        process.stdout.close()


def test_a_sign_of_life_halfway_keeps_the_window():
    state = main.State()
    state.beat("cycle")  # not watched yet: nothing to keep alive
    assert state.watched == {}
    state.beat("cycle", 60)
    state.watched["cycle"] = (main.time.monotonic() - 61, 60)
    assert state.stalled() == ["cycle"]
    state.beat("cycle")
    assert state.stalled() == []
    assert state.watched["cycle"][1] == 60


def test_a_long_match_reports_that_the_cycle_is_alive(tmp_path, feeds, monkeypatch):
    monkeypatch.setattr(matcher, "SAVE_EVERY", 1)
    state = main.State()
    importer, _ = _importer(tmp_path, state)
    state.watched["cycle"] = (main.time.monotonic() - 61, 60)
    importer.cycle()
    assert state.stalled() == []


def test_empty_settings_count_as_not_set():
    # `helm upgrade --reuse-values` with a chart that gained a value.
    assert main._number({"PLANNING_SECONDS": ""}, "PLANNING_SECONDS", 3600) == 3600
    assert main._number({"PLANNING_SECONDS": "0"}, "PLANNING_SECONDS", 3600) == 0
    assert main._switch({"BRIDGES": ""}, "BRIDGES") is True
    assert main._switch({"BRIDGES": "false"}, "BRIDGES") is False
