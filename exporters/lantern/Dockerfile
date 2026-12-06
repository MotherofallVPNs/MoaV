FROM python:3.15-alpine

# No docker CLI and no socket: this exporter polls lantern-box's Clash API over
# the Docker network and reads the state file the lantern container publishes.
# Nothing is downloaded at build time besides the GeoIP reader below, so there
# is no release binary to pin under dockerfiles/checksums/.

RUN pip install --no-cache-dir maxminddb

WORKDIR /app
COPY lib/geoip.py .
COPY lantern/main.py .
# Explicit modes: the checkout may be owner-only (umask 077) and COPY keeps that.
RUN chmod 644 /app/*.py

EXPOSE 9107

CMD ["python", "-u", "main.py"]
