#!/usr/bin/env python3
"""Export the local receiver's readings in acquisition order to CSV."""
import csv
import datetime
import json
import pathlib
import sqlite3
import sys

DEFAULT_DB = pathlib.Path.home() / "Library/Application Support/QuietOrganReceiver/performance.sqlite3"
FIELDS = ("appVersion build organ loading audioRunning rateHz bufferFrames callbacksTotal renderPeakPct "
          "overBudget peakVoices voices voiceLimit droppedTotal stolenTotal clippedTotal outputPeakLinear "
          "enabledStops lastNoteLatencyUs outputLeadUs appCpuPct systemCpuPct thermal sampleBytes footprintBytes swapBytes").split()


def export(db_path, destination):
    with sqlite3.connect(db_path.resolve().as_uri() + "?mode=ro", uri=True) as db:
        rows = db.execute("""SELECT session, captured, metrics FROM samples
            WHERE json_extract(metrics,'$.organ') IS NOT 'receiver-self-test' ORDER BY captured,batch,ordinal""")
        first = rows.fetchone()
        if first is None:
            return 0
        import itertools
        with destination.open("x", newline="", encoding="utf-8") as out:
            writer = csv.writer(out)
            writer.writerow(["session", "capturedUTC", *FIELDS])
            for count, (session, ts, metrics) in enumerate(itertools.chain([first], rows), 1):
                row = json.loads(metrics)
                instant = datetime.datetime.fromtimestamp(ts, datetime.timezone.utc).isoformat(timespec="milliseconds")
                writer.writerow([session, instant, *(row.get(key) for key in FIELDS)])
            return count


if __name__ == "__main__":
    when = datetime.datetime.now().strftime("%Y-%m-%d %H-%M-%S")
    path = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else pathlib.Path(__file__).with_name("Quiet Organ readings " + when + ".csv")
    count = export(DEFAULT_DB, path)
    print(f"Exported {count} readings to {path}" if count else "Waiting for the first Quiet Organ playing session.")
