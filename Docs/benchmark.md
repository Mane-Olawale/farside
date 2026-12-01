# Latency benchmark (Phase 5, exit criterion 5)

Compares Farside with RustDesk and Apple Screen Sharing on the same Mac, iPad and network.
Write the results into Docs/plan.md under Phase 5.

## Setup

- The same Mac and iPad for every run, both on power, the iPad's screen at full brightness.
- One network at a time: the home Wi-Fi first, then the same runs through the relay.
- The Mac shows `make run-testpattern`: its frame counter is what the camera reads.
- A phone camera at 240 fps facing both screens, so one video shows the Mac and the iPad.

## Each run

1. Connect with the tool under test, full screen on the iPad, at its default quality.
2. Record 10 seconds of the test pattern counting.
3. Step through the video frame by frame. For 20 frames, read the Mac's counter and the iPad's
   counter in the same camera frame. The difference times 1000 / 60 is the glass-to-glass
   latency in milliseconds for that sample.
4. Write down the median and the 95th percentile, and the stats overlay's frame age for
   Farside at the same moment, which should agree to within a few milliseconds.

## Tools

| Tool | How to connect |
| --- | --- |
| Farside | Your Macs, then the Mac, as usual. Quality Balanced |
| RustDesk | The RustDesk iPad app to the Mac's RustDesk ID, direct connection, its default codec |
| Screen Sharing | From the iPad, no native client: use a VNC app pointed at the Mac's Screen Sharing (System Settings, General, Sharing) |

## Result table

| Tool | Network | Median ms | p95 ms | Notes |
| --- | --- | --- | --- | --- |
| Farside | Home Wi-Fi | | | |
| RustDesk | Home Wi-Fi | | | |
| Screen Sharing | Home Wi-Fi | | | |
| Farside | Relay | | | |
