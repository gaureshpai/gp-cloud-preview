FROM busybox:1.36
EXPOSE 2222
RUN mkdir /empty
CMD ["httpd", "-f", "-p", "2222", "-h", "/empty"]
