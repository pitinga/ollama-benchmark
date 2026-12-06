FROM eclipse-temurin:25-jdk-noble
RUN apt-get update && apt-get install -y --no-install-recommends python3 libjavatuples-java junit5 libassertj-core-java && rm -rf /var/lib/apt/lists/*
ENV PYTHONDONTWRITEBYTECODE=1
