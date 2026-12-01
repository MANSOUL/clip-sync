FROM python:3.12-slim
WORKDIR /app
COPY server.py .
ENV DATA_DIR=/data PORT=8899
EXPOSE 8899
CMD ["python3", "server.py"]
