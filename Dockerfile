FROM python:3.12-slim
WORKDIR /app
COPY server.py .
# Flutter Web build output (app/build/web, uploaded by
# deploy-server.py as ./web). Served at / same-origin with the API.
COPY web ./web
ENV DATA_DIR=/data PORT=8899 WEB_DIR=/app/web
EXPOSE 8899
CMD ["python3", "server.py"]
