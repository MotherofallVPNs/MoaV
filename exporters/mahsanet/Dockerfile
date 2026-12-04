FROM python:3.11-alpine

# Stdlib only: polls the MahsaServer API over HTTPS (urllib) and reads the
# donations ledger from a read-only mount. No pip deps, no docker socket, no
# state of its own. The API key is read from the mounted .env at poll time, so
# it is never part of this image or of the container's environment.

WORKDIR /app
COPY mahsanet/main.py .
# Explicit modes: the checkout may be owner-only (umask 077) and COPY keeps that.
RUN chmod 644 /app/*.py

EXPOSE 9106

CMD ["python", "-u", "main.py"]
