# Pin a specific Jenkins LTS release on Java 21 for reproducible builds
FROM jenkins/jenkins:2.580.3-lts-jdk21

# Skip the interactive "Unlock Jenkins / Install plugins" setup wizard
ENV JAVA_OPTS="-Djenkins.install.runSetupWizard=false"

# Copy the plugin list into Jenkins' reference directory
COPY --chown=jenkins:jenkins plugins.txt /usr/share/jenkins/ref/plugins.txt

# Download and install the listed plugins (and their dependencies) into /usr/share/jenkins/ref/plugins/
RUN jenkins-plugin-cli --plugin-file /usr/share/jenkins/ref/plugins.txt
