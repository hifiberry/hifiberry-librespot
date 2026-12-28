#!/bin/bash
#
# start-librespot.sh - Librespot startup script
# This script handles startup of librespot with the system's pretty hostname
# and auto-configures audio parameters based on the detected sound card
#
# Version: 1.1.7
# Changelog:
# - v1.1.7: Skip a rejected audiocontrol token on restart, handle Login5
#           rejections and stop printing the access token to the journal.
# - v1.1.6: Start without credential persistence when the cache directory
#           belongs to another user, as on devices upgraded from 0.7.1.1 or
#           earlier, instead of keeping credentials there.
# - v1.1.5: Librespot now handles permissions of credentials file by itself.
#           Old workaround with mkdir removed. If credentials.json exists, set
#           it to 0600 to prevent librespot warnings.
# - v1.1.4: Do not pass the audiocontrol access token when it belongs to a free
#           Spotify account. librespot exits 1 on one and the unit restarted it
#           every ten seconds without end. It now starts on discovery and the
#           cache instead. Cached credentials of a free account, which
#           librespot logs in with and then refuses, are set aside like the
#           ones Spotify rejects.
# - v1.1.3: Added SYSTEM_CACHE environment knob and pass --system-cache so
#           librespot persists its credentials. Without it the reusable
#           credentials received over zeroconf only ever live in memory, so a
#           restarted player cannot reconnect on its own. Per-user
#           (~/.librespot) or /var/lib/librespot, the same split raat and
#           squeezelite use. The directory is forced to 0700 on every start,
#           and persistence is skipped when it cannot be created or secured.
#           Cached credentials that Spotify explicitly rejects are renamed to
#           credentials.json.rejected, so the next start falls back to
#           discovery instead of failing on them again.
# - v1.1.2: Added VOLUME_CTRL environment knob to select librespot's volume curve
#           (linear|log|cubic|fixed). Default remains "linear" (unchanged behaviour);
#           integrators can override via a systemd drop-in (Environment=VOLUME_CTRL=cubic).
# - v1.1.1: Fixed parameter name from --mdns-backend to --zeroconf-backend for compatibility
#           Updated variable names to match librespot's actual command line options
# - v1.1.0: Added Avahi daemon availability check when using Avahi as MDNS backend
#           Waits up to 30 seconds for Avahi to become responsive
#           Added explicit --mdns-backend parameter to librespot options
#

# User validation check
# Allow running as root, or as the user specified in /etc/hifiberry.user
CURRENT_USER=$(whoami)
if [ "$CURRENT_USER" != "root" ]; then
    if [ -f "/etc/hifiberry.user" ]; then
        AUTHORIZED_USER=$(cat /etc/hifiberry.user 2>/dev/null | tr -d '\n\r ')
        if [ "$CURRENT_USER" != "$AUTHORIZED_USER" ]; then
            echo "Error: not starting librespot, this should run as user $AUTHORIZED_USER"
            exit 0
        fi
    else
        echo "Error: not starting librespot, /etc/hifiberry.user not found and not running as root"
        exit 0
    fi
fi

# Sound card detection check
echo "Checking for sound card..."
if ! /usr/bin/config-soundcard --detect >/dev/null 2>&1; then
    echo "No sound card detected, not starting librespot"
    exit 0
fi
echo "Sound card detected successfully."

# Set default values for librespot
BITRATE=320

# Audio backend: alsa|rodio|pipe|subprocess.
# alsa closes the device when playback stops, so the sound card can go idle
# and an amplifier can enter standby. rodio keeps its stream running and
# sends silence, and it does not recover when the audio server restarts.
# Integrators can override it via a systemd drop-in, e.g.:
#   [Service]
#   Environment=BACKEND=rodio
BACKEND="${BACKEND:-alsa}"

# Volume control curve: linear|log|cubic|fixed.
# Default "linear" keeps the existing behaviour. Integrators can override it
# without forking this wrapper via a systemd drop-in, e.g.:
#   [Service]
#   Environment=VOLUME_CTRL=cubic
VOLUME_CTRL="${VOLUME_CTRL:-linear}"

# Directory where librespot persists credentials and volume.
# This is not the audio cache: --disable-audio-cache stays on below, and
# --system-cache never stores audio, only credentials.json and volume, a few
# hundred bytes in total.
#
# Per-user (~/.librespot) for the user service, system directory otherwise:
# the same split start-raat and start-squeezelite use. /var/lib/librespot is
# also where spotify-event.sh already looks.
#
# Integrators can point it elsewhere, or disable persistence with an empty
# value, via a systemd drop-in:
#   [Service]
#   Environment=SYSTEM_CACHE=/var/lib/hifiberry/librespot
SYSTEM_CACHE_DEFAULT="/var/lib/librespot"
if [ -n "${XDG_RUNTIME_DIR:-}" ] || [ -n "${XDG_SESSION_ID:-}" ]; then
  # Likely running as a user service/session
  SYSTEM_CACHE_DEFAULT="$HOME/.librespot"
fi
SYSTEM_CACHE="${SYSTEM_CACHE-$SYSTEM_CACHE_DEFAULT}"

# MDNS backend
ZEROCONF_BACKEND="avahi"

# Check if Avahi daemon is running when ZEROCONF_BACKEND is set to avahi
# This ensures Librespot has functioning mDNS capabilities before starting
# We check both that the process exists and that it's actually responding to queries
if [ "$ZEROCONF_BACKEND" = "avahi" ]; then
  echo "Checking if Avahi daemon is running..."
  ATTEMPTS=0
  MAX_ATTEMPTS=6  # 6 attempts x 5 seconds = 30 seconds max wait time
  
  while [ $ATTEMPTS -lt $MAX_ATTEMPTS ]; do
    # Check if avahi-daemon is running and listening
    if pgrep avahi-daemon >/dev/null && avahi-browse -a -t >/dev/null 2>&1; then
      echo "Avahi daemon is running and responding."
      break
    else
      ATTEMPTS=$((ATTEMPTS + 1))
      if [ $ATTEMPTS -lt $MAX_ATTEMPTS ]; then
        echo "Avahi daemon is not ready. Waiting 5 seconds... (Attempt $ATTEMPTS/$MAX_ATTEMPTS)"
        sleep 5
      else
        echo "Warning: Avahi daemon is not running or not responding after 30 seconds."
        echo "Librespot may have limited zeroconf/mDNS functionality."
      fi
    fi
  done
fi

# Get the pretty hostname first, then try normal hostname, and finally use HiFiBerry as fallback
PRETTY_HOSTNAME=$(hostnamectl hostname --pretty 2>/dev/null)
if [ $? -ne 0 ] || [ -z "$PRETTY_HOSTNAME" ]; then
  # Try to get normal hostname
  PRETTY_HOSTNAME=$(hostname 2>/dev/null)
  if [ $? -ne 0 ] || [ -z "$PRETTY_HOSTNAME" ]; then
    PRETTY_HOSTNAME="HiFiBerry"
  fi
fi

# Path to the event handler script
EVENT_HANDLER="/usr/bin/spotify-event"

# check if /usr/bin/audiocontrol_notify_librespot exists and is executable and use this as the event handler
if [ -x /usr/bin/audiocontrol_notify_librespot ]; then
  EVENT_HANDLER="/usr/bin/audiocontrol_notify_librespot"
fi


# Build basic librespot command with options
LIBRESPOT_CMD="/usr/bin/librespot"
LIBRESPOT_OPTS=("--name" "$PRETTY_HOSTNAME" 
                "--backend" "$BACKEND" 
                "--bitrate" "$BITRATE"
                "--disable-audio-cache"
                "--onevent" "$EVENT_HANDLER"
                "--volume-ctrl" "$VOLUME_CTRL"
                "--zeroconf-backend" "$ZEROCONF_BACKEND")  # Explicitly set the zeroconf backend

# Persist credentials, so a restart does not depend on a client pushing them
# back over zeroconf. librespot creates the directory and writes
# credentials.json 0600, but a file from an older version is world readable.
# A directory that belongs to another user is not used: on a device upgraded
# from 0.7.1.1 or earlier /var/lib/librespot is still 0775 and owned by the
# retired librespot system user, and credentials do not belong in a
# directory another user controls. The player then starts without
# persistence rather than not at all.
CACHED_CREDENTIALS=""
if [ -n "$SYSTEM_CACHE" ]; then
  if [ -e "$SYSTEM_CACHE" ] && [ ! -O "$SYSTEM_CACHE" ]; then
    echo "Warning: $SYSTEM_CACHE belongs to $(stat -c %U "$SYSTEM_CACHE"), not $(id -un), starting without credential persistence."
  else
    LIBRESPOT_OPTS+=("--system-cache" "$SYSTEM_CACHE")
    CACHED_CREDENTIALS="$SYSTEM_CACHE/credentials.json"
    if [ -f "$CACHED_CREDENTIALS" ]; then
      chmod 600 "$CACHED_CREDENTIALS"
    fi
  fi
fi

# The user service keeps its runtime directory across systemd restarts,
# even when credential persistence is disabled. Never store the token.
REJECTED_TOKEN_FILE=""
TOKEN_HASH=""
if [ -n "${XDG_RUNTIME_DIR:-}" ] && [ -d "$XDG_RUNTIME_DIR" ] && [ -O "$XDG_RUNTIME_DIR" ]; then
  REJECTED_TOKEN_FILE="$XDG_RUNTIME_DIR/librespot-rejected-token"
fi

if ! TOKEN=$(curl -sf http://localhost:1080/api/spotify/access_token) || [ -z "$TOKEN" ]; then
  TOKEN=""
  echo "No access token available on audiocontrol"
elif [ -n "$REJECTED_TOKEN_FILE" ]; then
  TOKEN_HASH=$(printf '%s' "$TOKEN" | sha256sum)
  TOKEN_HASH=${TOKEN_HASH%% *}
  if [ -n "$TOKEN_HASH" ] && [ -f "$REJECTED_TOKEN_FILE" ] &&
     [ "$(<"$REJECTED_TOKEN_FILE")" = "$TOKEN_HASH" ]; then
    echo "Skipping the previously rejected audiocontrol token"
    TOKEN=""
  fi
fi

ACTIVE_TOKEN_HASH=""
if [ -n "$TOKEN" ]; then
  # librespot only plays for premium accounts. Given the token of a free one
  # it exits 1 ("does not support free accounts"), and systemd restarts it
  # every RestartSec for ever, logging in to Spotify each time. So ask Spotify
  # what the account is first, and leave the token out for a free one: the
  # player then starts on discovery and the cache, and a premium account
  # selecting it from a Spotify client still works. Only a definite "free" or
  # "open" counts. A lookup that fails or has no product says nothing, and
  # the token is used as before.
  PRODUCT=$(curl -sf --max-time 5 -H "Authorization: Bearer $TOKEN" \
              https://api.spotify.com/v1/me 2>/dev/null |
            sed -n 's/.*"product" *: *"\([^"]*\)".*/\1/p')
  case "$PRODUCT" in
    free|open)
      echo "The Spotify account linked in audiocontrol is not a premium account ($PRODUCT), not using its access token."
      ;;
    *)
      echo "Successfully obtained access token from audiocontrol, using it"
      LIBRESPOT_OPTS+=("--access-token" "$TOKEN")
      # The token takes precedence: librespot does not log in with the cache.
      ACTIVE_TOKEN_HASH="$TOKEN_HASH"
      CACHED_CREDENTIALS=""
      ;;
  esac
fi

# Try to get both mixer name and hardware index from configurator
if command -v config-soundcard >/dev/null 2>&1; then
  MIXER_NAME=$(config-soundcard --no-eeprom --volume-control-softvol 2>/dev/null)
  HW_INDEX=$(config-soundcard --no-eeprom --hw 2>/dev/null)
  
  # Only use all three audio options together if both mixer and hw index are available
  if [ $? -eq 0 ] && [ -n "$MIXER_NAME" ] && [ -n "$HW_INDEX" ]; then
    echo "Using mixer control: $MIXER_NAME and hardware device: hw:$HW_INDEX"
    LIBRESPOT_OPTS+=("--mixer" "alsa")
    LIBRESPOT_OPTS+=("--alsa-mixer-control" "$MIXER_NAME")
    LIBRESPOT_OPTS+=("--alsa-mixer-device" "hw:$HW_INDEX")
  fi
fi

# An AP login can write reusable credentials before Login5 rejects them.
# After a token failure, try the cache independently on the next start.
# Only quarantine the file if the login without a token also fails.
# librespot's stderr runs through this filter, which forwards every line
# unchanged. It ignores SIGTERM so that systemd reaping the unit once librespot
# has exited cannot cut it off before it has read the final error; it still
# ends on its own, at end of input, when librespot exits.
watch_rejected_credentials() {
  local credentials="$1" line authenticated=false
  trap '' TERM INT
  while IFS= read -r line || [ -n "$line" ]; do
    printf '%s\n' "$line"
    case "$line" in
      *"librespot_core::session] Authenticated as "*)
        authenticated=true
        ;;
      *"librespot_core::session] Connecting to AP "*)
        # A new session after a successful AP login may use credentials
        # supplied over zeroconf. Do not blame the original login for it.
        if [ "$authenticated" = true ]; then
          cat
          return
        fi
        ;;
      *"could not initialize spirc: Invalid state { Login request was denied: INVALID_CREDENTIALS }"* | \
      *"Login failed with reason: Bad credentials"* | \
      *"Login failed with reason: Could not validate credentials"* | \
      *"Login failed with reason: Premium account required"* | \
      *'does not support "free" accounts'*)
        if [ -n "$ACTIVE_TOKEN_HASH" ]; then
          if (umask 077; printf '%s\n' "$ACTIVE_TOKEN_HASH" > "$REJECTED_TOKEN_FILE"); then
            echo "Spotify rejected the audiocontrol login, skipping this token on restart."
          fi
        elif [ -f "$credentials" ] && mv -f "$credentials" "$credentials.rejected"; then
          echo "Spotify rejected the cached credentials, moved them to $credentials.rejected. Select this player from a Spotify client to authenticate again."
        fi
        ;;
    esac
  done
}

if [ -n "$CACHED_CREDENTIALS" ] || [ -n "$ACTIVE_TOKEN_HASH" ]; then
  exec 3>&2
  exec 2> >(watch_rejected_credentials "$CACHED_CREDENTIALS" >&3 2>&3)
  exec 3>&-
fi

# The command line may contain an access token.
echo "Starting Librespot with device name: $PRETTY_HOSTNAME"

# Run librespot with the configured options
exec $LIBRESPOT_CMD "${LIBRESPOT_OPTS[@]}"