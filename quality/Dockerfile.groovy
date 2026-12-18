FROM eclipse-temurin:21-jdk-noble
RUN apt-get update && apt-get install -y --no-install-recommends python3 maven && rm -rf /var/lib/apt/lists/*
COPY groovy-pom.xml /tmp/groovy-pom.xml
RUN mvn -B -ntp -f /tmp/groovy-pom.xml org.apache.maven.plugins:maven-dependency-plugin:3.8.1:copy-dependencies -DoutputDirectory=/opt/quality/lib && rm -rf /root/.m2 /tmp/groovy-pom.xml
