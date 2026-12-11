#!/usr/bin/env bash
# Waybar JSON weather: Open-Meteo (°C), no API key. Kensington VIC 3031.
# Previously used the BOM endpoint api.weather.bom.gov.au, but it is now fronted
# by Akamai and returns HTTP 403 Forbidden to non-browser clients, so we use the
# free Open-Meteo API instead (https://open-meteo.com/en/docs).
set -uo pipefail
command -v python3 >/dev/null 2>&1 || {
  printf '%s\n' '{"text":"⚠️ Weather","tooltip":"Install python3"}'
  exit 0
}
exec python3 - "$@" <<'PY'
import json
import math
import re
import sys
import time
import urllib.error
import urllib.request
from datetime import datetime
from typing import Any, Dict, Optional
from zoneinfo import ZoneInfo

# Kensington, VIC 3031 (Open-Meteo snaps to the nearest grid cell).
LAT = -37.788
LON = 144.933
LABEL = "Kensington, Melbourne"
API = "https://api.open-meteo.com/v1/forecast"
QUERY = (
    "?latitude={lat}&longitude={lon}"
    "&current=temperature_2m,relative_humidity_2m,apparent_temperature,"
    "precipitation,weather_code,wind_speed_10m,wind_gusts_10m,wind_direction_10m"
    "&daily=weather_code,temperature_2m_max,temperature_2m_min,uv_index_max,"
    "precipitation_sum"
    "&timezone=Australia%2FMelbourne&forecast_days=1&wind_speed_unit=kmh"
).format(lat=LAT, lon=LON)
URL = API + QUERY
UA = "Mozilla/5.0 (compatible; WaybarWeather/1.0; +personal desktop)"
TZ_MEL = ZoneInfo("Australia/Melbourne")

# WMO weather codes <-> short text + icon.
WMO_DESCRIPTOR: Dict[int, str] = {
    0: "Sunny",
    1: "Mostly sunny",
    2: "Partly cloudy",
    3: "Overcast",
    45: "Fog",
    48: "Rime fog",
    51: "Light drizzle",
    53: "Drizzle",
    55: "Heavy drizzle",
    56: "Freezing drizzle",
    57: "Heavy freezing drizzle",
    61: "Light rain",
    63: "Rain",
    65: "Heavy rain",
    66: "Freezing rain",
    67: "Heavy freezing rain",
    71: "Light snow",
    73: "Snow",
    75: "Heavy snow",
    77: "Snow grains",
    80: "Light showers",
    81: "Showers",
    82: "Heavy showers",
    85: "Snow showers",
    86: "Heavy snow showers",
    95: "Thunderstorm",
    96: "Thunderstorm with hail",
    99: "Severe thunderstorm with hail",
}
WMO_ICON: Dict[int, str] = {
    0: "☀️",
    1: "🌤️",
    2: "⛅",
    3: "☁️",
    45: "🌫️",
    48: "🌫️",
    51: "🌦️",
    53: "🌦️",
    55: "🌧️",
    56: "🌧️",
    57: "🌧️",
    61: "🌦️",
    63: "🌧️",
    65: "🌧️",
    66: "🌧️",
    67: "🌧️",
    71: "🌨️",
    73: "🌨️",
    75: "❄️",
    77: "❄️",
    80: "🌦️",
    81: "🌧️",
    82: "🌧️",
    85: "🌨️",
    86: "❄️",
    95: "⛈️",
    96: "⛈️",
    99: "⛈️",
}


def out_error(msg: str) -> None:
    print(json.dumps({"text": "⚠️ Weather", "tooltip": msg}, ensure_ascii=False))
    sys.exit(0)


def get_json() -> Dict[str, Any]:
    req = urllib.request.Request(URL, headers={"User-Agent": UA}, method="GET")
    with urllib.request.urlopen(req, timeout=15) as resp:
        return json.loads(resp.read().decode())


def get_json_retry(attempts: int = 8, delay_s: float = 2.5) -> Dict[str, Any]:
    """Retry fetches after resume when DNS/routing may not be ready yet (~20s total)."""
    last_exc: Optional[Exception] = None
    for attempt in range(attempts):
        try:
            return get_json()
        except (OSError, urllib.error.HTTPError, urllib.error.URLError, json.JSONDecodeError) as exc:
            last_exc = exc
            if attempt < attempts - 1:
                time.sleep(delay_s)
    assert last_exc is not None
    raise last_exc


def descriptor(code: Any) -> str:
    try:
        return WMO_DESCRIPTOR.get(int(code), "Unknown")
    except (TypeError, ValueError):
        return "Unknown"


def icon_from_code(code: Any) -> str:
    try:
        return WMO_ICON.get(int(code), "🌡️")
    except (TypeError, ValueError):
        return "🌡️"


def format_observation_time(iso_local: Optional[str]) -> Optional[str]:
    """Format Open-Meteo local timestamp (e.g. 2026-12-09T15:15) for display."""
    if not iso_local:
        return None
    try:
        dt = datetime.fromisoformat(iso_local)
    except ValueError:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=TZ_MEL)
    return dt.astimezone(TZ_MEL).strftime("%a %d %b %H:%M %Z")


def css_class_from_descriptor(key: str) -> str:
    """Stable class name for Waybar CSS (e.g. openmeteo-sunny)."""
    slug = re.sub(r"[^a-z0-9]+", "-", key.lower()).strip("-")
    return "openmeteo-{}".format(slug if slug else "unknown")


def compass(deg: Any) -> str:
    try:
        d = float(deg) % 360.0
    except (TypeError, ValueError):
        return ""
    dirs = ("N", "NNE", "NE", "ENE", "E", "ESE", "SE", "SSE",
            "S", "SSW", "SW", "WSW", "W", "WNW", "NW", "NNW")
    return dirs[int((d + 11.25) // 22.5) % 16]


def uv_category(idx: float) -> str:
    if idx < 3:
        return "Low"
    if idx < 6:
        return "Moderate"
    if idx < 8:
        return "High"
    if idx < 11:
        return "Very high"
    return "Extreme"


def dew_point_c(temp_c: float, humidity_pct: float) -> Optional[float]:
    """Dew point via Magnus formula (Alduchov & Eskridge constants, over water)."""
    if humidity_pct is None or humidity_pct <= 0:
        return None
    rh = min(max(float(humidity_pct), 1.0), 100.0)
    a, b = 17.62, 243.12
    gamma = math.log(rh / 100.0) + (a * temp_c) / (b + temp_c)
    return (b * gamma) / (a - gamma)


def saturation_vapour_pressure_kpa(temp_c: float) -> float:
    """Saturation vapour pressure over water (kPa), same Magnus constants as dew_point_c."""
    a, b = 17.62, 243.12
    return 0.6112 * math.exp((a * temp_c) / (b + temp_c))


def vpd_kpa(temp_c: float, dp_c: float) -> float:
    """Vapour pressure deficit: how much more moisture the air can absorb (kPa)."""
    return saturation_vapour_pressure_kpa(temp_c) - saturation_vapour_pressure_kpa(dp_c)


def drying_verdict(temp_c: float, dp_c: float) -> str:
    """Clothes-drying outlook from vapour pressure deficit (the actual evaporation driver).

    Dew point alone only says how much moisture the air holds, not how much more it
    can take. Saturated dawn air (T ≈ Td) has VPD ≈ 0 and dries nothing, even though
    a 7 °C dew point looks "low" in absolute terms.
    """
    vpd = vpd_kpa(temp_c, dp_c)
    if vpd < 0.2:
        return "🏠 in — air saturated, no drying"
    if vpd < 0.5:
        return "🏠 in — barely drying"
    if vpd < 0.8:
        return "👕 out — slow drying"
    if vpd < 1.2:
        return "👕 out — good drying"
    if vpd < 1.6:
        return "👕 out — excellent drying"
    return "👕 out — fastest drying"


try:
    body = get_json_retry()
except (OSError, urllib.error.HTTPError, urllib.error.URLError, json.JSONDecodeError) as e:
    out_error("Failed to fetch weather ({})".format(e))

if body.get("error"):
    out_error(str(body.get("reason") or "Weather API error"))

cur = body.get("current") or {}
if not isinstance(cur, dict) or "temperature_2m" not in cur:
    out_error("No current weather data")

daily = body.get("daily") or {}
days = daily if isinstance(daily, dict) else {}

def day_value(key: str, default: Any = None) -> Any:
    vals = days.get(key)
    if isinstance(vals, list) and vals:
        return vals[0]
    return default

day_code = day_value("weather_code")
short_text = descriptor(day_code)
icon_key = short_text

dew_line = ""
try:
    dp = dew_point_c(float(cur["temperature_2m"]), float(cur.get("relative_humidity_2m")))
except (TypeError, ValueError):
    dp = None
if dp is not None:
    t_now = float(cur["temperature_2m"])
    dew_line = "Dew point: {:.1f}°C · VPD {:.2f} kPa ({})".format(
        dp, vpd_kpa(t_now, dp), drying_verdict(t_now, dp)
    )

uv_line = ""
uv_max = day_value("uv_index_max")
if uv_max is not None:
    try:
        uv_f = float(uv_max)
    except (TypeError, ValueError):
        pass
    else:
        uv_line = "UV (today): {:.1f} ({})".format(uv_f, uv_category(uv_f))

today_range = ""
try:
    t_min = float(day_value("temperature_2m_min"))
    t_max = float(day_value("temperature_2m_max"))
    today_range = " ({:.0f}–{:.0f}°C)".format(t_min, t_max)
except (TypeError, ValueError):
    pass

rain = day_value("precipitation_sum", cur.get("precipitation", "?"))

obs_when = format_observation_time(cur.get("time"))

tooltip_lines = ["{} — Open-Meteo".format(LABEL)]
if obs_when:
    tooltip_lines.append("Observed: {}".format(obs_when))
tooltip_lines.extend(
    [
        "Now: {:.1f}°C (feels {:.1f}°C)".format(
            float(cur["temperature_2m"]),
            float(cur.get("apparent_temperature", cur["temperature_2m"])),
        ),
        "Humidity: {}%".format(cur.get("relative_humidity_2m", "?")),
    ]
    + ([dew_line] if dew_line else [])
    + [
        "Wind: {} km/h {}".format(
            cur.get("wind_speed_10m", "?"), compass(cur.get("wind_direction_10m"))
        ).rstrip(),
        "Gust: {} km/h".format(cur.get("wind_gusts_10m", "?")),
        "Rain today: {} mm".format(rain),
        "Today: {}{}".format(short_text, today_range),
    ]
)
if uv_line:
    tooltip_lines.append(uv_line)

t = float(cur["temperature_2m"])
f = float(cur.get("apparent_temperature", t))
temp_s = "{:.0f}".format(t)
feel_s = "{:.0f}".format(f)
icon = icon_from_code(cur.get("weather_code", day_code))
if temp_s == feel_s:
    bar_text = "{} {}°C".format(icon, temp_s)
else:
    bar_text = "{} {}°C ({}°C)".format(icon, temp_s, feel_s)

print(
    json.dumps(
        {
            "text": bar_text,
            "tooltip": "\n".join(tooltip_lines),
            "class": css_class_from_descriptor(icon_key),
            "alt": "Weather: {} degrees, feels like {}. {}".format(temp_s, feel_s, short_text),
        },
        ensure_ascii=False,
    )
)
PY
