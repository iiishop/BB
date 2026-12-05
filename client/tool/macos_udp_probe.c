#include <arpa/inet.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

static void fail(const char *stage) {
  int error = errno;
  fprintf(stderr, "%s: errno=%d (%s)\n", stage, error, strerror(error));
  exit(1);
}

int main(int argc, char **argv) {
  if (argc != 3) return 2;
  int fd = socket(AF_INET, SOCK_DGRAM, 0);
  if (fd < 0) fail("socket");
  struct timeval timeout = {.tv_sec = 2, .tv_usec = 0};
  if (setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)) < 0) {
    fail("setsockopt");
  }

  struct sockaddr_in peer = {
      .sin_family = AF_INET,
      .sin_port = htons((unsigned short)atoi(argv[2])),
      .sin_addr.s_addr = htonl(INADDR_LOOPBACK),
  };
  if (strcmp(argv[1], "connected") == 0) {
    if (connect(fd, (struct sockaddr *)&peer, sizeof(peer)) < 0) fail("connect");
    if (send(fd, "ping", 4, 0) != 4) fail("send");
  } else {
    struct sockaddr_in local = {
        .sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    if (bind(fd, (struct sockaddr *)&local, sizeof(local)) < 0) fail("bind");
    if (sendto(fd, "ping", 4, 0, (struct sockaddr *)&peer, sizeof(peer)) != 4) {
      fail("sendto");
    }
  }

  char reply[8];
  ssize_t size = recv(fd, reply, sizeof(reply), 0);
  if (size < 0) fail("recv");
  if (size != 4 || memcmp(reply, "pong", 4) != 0) return 2;
  puts("received pong");
  close(fd);
  return 0;
}
