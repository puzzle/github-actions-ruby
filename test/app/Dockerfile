FROM busybox
ARG GITHUB_SHA
COPY app.rb /app/
RUN echo "${GITHUB_SHA}" > /app/REVISION
