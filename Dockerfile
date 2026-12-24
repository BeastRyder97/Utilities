
# ==========================================
# STAGE 1 - TOMCAT 9
# ==========================================

FROM tomcat:9.0-jdk17-temurin AS tomcat-source

# ==========================================
# STAGE 2 - JAVA 26 RUNTIME
# ==========================================

FROM eclipse-temurin:26.0.2.1_1-jdk-noble

# ==========================================
# INSTALL REQUIRED PACKAGES
# ==========================================

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        fontconfig \
        fonts-dejavu-core \
        fonts-noto-core \
        ca-certificates \
        tzdata \
    && fc-cache -f \
    && rm -rf /var/lib/apt/lists/*

# ==========================================
# COPY TOMCAT 9
# ==========================================

COPY --from=tomcat-source \
    /usr/local/tomcat \
    /usr/local/tomcat

ENV CATALINA_HOME=/usr/local/tomcat
ENV CATALINA_BASE=/usr/local/tomcat

ENV PATH="${CATALINA_HOME}/bin:${PATH}"

WORKDIR /usr/local/tomcat

# ==========================================
# REMOVE DEFAULT WEB APPLICATIONS
# ==========================================

RUN rm -rf /usr/local/tomcat/webapps/*

# ==========================================
# DEPLOY IMS APPLICATION
# ==========================================

COPY AssetManagement.war /usr/local/tomcat/webapps/ROOT.war

RUN test -s /usr/local/tomcat/webapps/ROOT.war

# ==========================================
# RENDER CONFIGURATION
# ==========================================

ENV PORT=10000

ENV JAVA_TOOL_OPTIONS="-Djava.awt.headless=true -Dfile.encoding=UTF-8"

# ==========================================
# CONFIGURE TOMCAT PORT
# ==========================================

RUN sed -i \
        's/<Server port="8005"/<Server port="-1"/' \
        /usr/local/tomcat/conf/server.xml \
    && sed -i \
        's/port="8080"/port="10000"/' \
        /usr/local/tomcat/conf/server.xml

# ==========================================
# APPLICATION ERROR LOGGING
# ==========================================

RUN printf '\n\
org.apache.catalina.core.ContainerBase.[Catalina].[localhost].handlers = java.util.logging.ConsoleHandler\n\
org.apache.catalina.core.ContainerBase.[Catalina].[localhost].level = FINE\n\
java.util.logging.ConsoleHandler.level = FINE\n' \
    >> /usr/local/tomcat/conf/logging.properties

# ==========================================
# VERIFY JAVA VERSION
# ==========================================

RUN java -version

# ==========================================
# EXPOSE RENDER PORT
# ==========================================

EXPOSE 10000


# ==========================================
# TAILSCALE DEPENDENCIES
# ==========================================

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        curl \
        ca-certificates \
        python3 \
    && rm -rf /var/lib/apt/lists/*

# ==========================================
# INSTALL TAILSCALE
# ==========================================

RUN curl -fsSL https://tailscale.com/install.sh | sh

# ==========================================
# COPY MYSQL TCP BRIDGE
# ==========================================

COPY mysql-tailscale-proxy.py \
    /usr/local/bin/mysql-tailscale-proxy.py

# ==========================================
# COPY STARTUP SCRIPT
# ==========================================

COPY start-render.sh \
    /usr/local/bin/start-render.sh

RUN chmod +x /usr/local/bin/start-render.sh


# ==========================================
# START TOMCAT
# ==========================================

CMD ["/usr/local/bin/start-render.sh"]
