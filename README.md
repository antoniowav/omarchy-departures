# Departures for Omarchy

**Your next departure, in your bar.** A live departure board for any public
transport stop in Sweden — every operator, one widget: SL, Västtrafik,
Skånetrafiken, SJ, and everything else that reports to
[Trafiklab](https://www.trafiklab.se)'s national ResRobot API.

The bar shows a countdown to your next departure. Click it for the board:
line numbers, destinations, scheduled times, live countdowns, and delay
minutes in orange when realtime data says you have time for another coffee.

## Features

- Next-departure countdown in the bar, with a metro/bus/train/tram/ferry glyph
- Departure board panel: line badges, destinations, times, live countdowns
- Realtime delays shown as `+N` minutes when operators report them
- Any stop in Sweden — type its name, the widget resolves it via stop lookup
- Configurable number of departures shown
- API-friendly: one board request every two minutes, well inside Trafiklab's
  free tier (30,000 calls/month); countdowns tick locally in between
- Theme aware — follows your Omarchy theme like the built-in widgets
- Multiple instances allowed: add one widget per stop

## Install

```bash
omarchy plugin add https://github.com/antoniowav/omarchy-departures.git --enable
```

## Remove

```bash
omarchy plugin remove io.github.antoniowav.departures
```

## Setup — bring your own free API key

1. Create a free account at [trafiklab.se](https://www.trafiklab.se)
2. Create a project and request a **ResRobot v2.1** API key (granted instantly)
3. Configure the widget from a terminal:

```bash
omarchy bar set io.github.antoniowav.departures apiKey "your-key-here"
omarchy bar set io.github.antoniowav.departures stop "Odenplan"
```

The panel header shows which stop the name resolved to. Settings can also be
edited directly on the widget's entry in `~/.config/omarchy/shell.json`, which
hot-reloads on save.

## Settings

| Key | Default | Meaning |
|-----|---------|---------|
| `apiKey` | — | Your Trafiklab ResRobot v2.1 key |
| `stop` | — | Stop name, resolved via ResRobot stop lookup |
| `maxDepartures` | `8` | Departures shown in the panel (1–15) |
| `refreshMinutes` | `2` | Board refresh interval in minutes (2–30) |

Middle-click the widget to force a refresh.

## Dependencies

None beyond what Omarchy ships: `curl` for fetching, rendered by the Omarchy
Quattro shell. External service: the Trafiklab ResRobot v2.1 API, with your
own key. No telemetry.

## Data

Departure data from [Trafiklab](https://www.trafiklab.se) ResRobot v2.1,
covering all Swedish public transport operators. Realtime coverage varies by
operator; scheduled times are shown when realtime is unavailable.

## License

MIT
