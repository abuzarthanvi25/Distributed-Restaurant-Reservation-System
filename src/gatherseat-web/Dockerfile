# GatherSeat Java/Tomcat web application. Build context: src/gatherseat-web
#   docker build -t gatherseat-web src/gatherseat-web              (runtime image, default target)
#   docker build --target test src/gatherseat-web                  (compile + run JUnit tests)

FROM maven:3.9-eclipse-temurin-21 AS build
WORKDIR /app
COPY pom.xml ./
RUN mvn -B dependency:go-offline
COPY src ./src
RUN mvn -B package -DskipTests

FROM build AS test
RUN mvn -B test

FROM tomcat:11-jdk21 AS runtime
RUN command -v curl >/dev/null || (apt-get update && apt-get install -y --no-install-recommends curl && rm -rf /var/lib/apt/lists/*)
RUN rm -rf /usr/local/tomcat/webapps/*
COPY --from=build /app/target/gatherseat-web-1.0-SNAPSHOT.war /usr/local/tomcat/webapps/ROOT.war
EXPOSE 8080
CMD ["catalina.sh", "run"]
