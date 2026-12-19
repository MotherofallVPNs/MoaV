FROM python:3.15-alpine

# No docker CLI: this exporter reads the snapshots the xray container
# publishes, so it needs no access to the container runtime. No GeoIP either:
# client addresses are resolved to a country inside the xray container
# (xray/logstats.py) and never reach this one.

WORKDIR /app
COPY lib/lifetime.py .
COPY xray/main.py .
# Explicit modes: the checkout may be owner-only (umask 077) and COPY keeps that.
RUN chmod 644 /app/*.py

EXPOSE 9103

CMD ["python", "-u", "main.py"]
