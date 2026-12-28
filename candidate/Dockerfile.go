FROM scratch
COPY --chmod=0555 server /server
USER 1000:1001
ENTRYPOINT ["/server"]
