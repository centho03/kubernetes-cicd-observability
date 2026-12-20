# Pin a specific Jenkins LTS release on Java 21 for reproducible builds
ARG JENKINS_VERSION=2.541.3
FROM jenkins/jenkins:${JENKINS_VERSION}-lts-jdk21

# Skip the interactive "Unlock Jenkins / Install plugins" setup wizard
ENV JAVA_OPTS="-Djenkins.install.runSetupWizard=false"

# Copy the plugin list into Jenkins' reference directory
COPY --chown=jenkins:jenkins plugins.txt /usr/share/jenkins/ref/plugins.txt

# Download and install the listed plugins (and their dependencies) into /usr/share/jenkins/ref/plugins/
RUN jenkins-plugin-cli --plugin-file /usr/share/jenkins/ref/plugins.txt
