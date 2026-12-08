FROM python:3.13-alpine
WORKDIR /app
COPY Gateway/requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY Gateway/server.py .
USER 65534:65534
EXPOSE 8080
CMD ["python", "-B", "server.py"]
