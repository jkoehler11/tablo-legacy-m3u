# One image for both services: the bridge needs ffmpeg, the EPG filter does not.
FROM python:3.12-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends ffmpeg \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /app
# Every module, not a hand-maintained list: a module left off such a list is an
# ImportError inside the container's restart loop, which is how dvbcc.py shipped
# broken. scripts/smoke-test.sh imports everything in /app and boots the bridge,
# so that class of bug fails CI instead of a user's deploy.
COPY *.py /app/
ENV PORT=8050 \
    GUIDE_XML=/data/guide.xml \
    EPG_CONFIG=/data/channels.json \
    EPG_OUT=/data/guide.xml
EXPOSE 8050
CMD ["python3", "-u", "/app/tablo_bridge.py"]
