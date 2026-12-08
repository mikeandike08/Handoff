package com.mikeandike.handoff.service;

import java.io.IOException;
import java.io.InputStream;
import java.io.RandomAccessFile;
import java.net.http.HttpClient;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Duration;
import java.time.Instant;
import java.util.Arrays;
import java.util.Comparator;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.http.HttpHeaders;
import org.springframework.http.MediaType;
import org.springframework.http.client.JdkClientHttpRequestFactory;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Service;
import org.springframework.util.unit.DataSize;
import org.springframework.web.client.ResourceAccessException;
import org.springframework.web.client.RestClient;
import org.springframework.web.client.RestClientException;
import org.springframework.web.client.RestClientResponseException;
import org.springframework.web.multipart.MultipartFile;

import com.mikeandike.handoff.dto.DeviceInfo;
import com.mikeandike.handoff.dto.StartTextTransferRequest;
import com.mikeandike.handoff.dto.StartTransferRequest;
import com.mikeandike.handoff.dto.TransferDecision;
import com.mikeandike.handoff.dto.TransferRequest;
import com.mikeandike.handoff.dto.TransferView;
import com.mikeandike.handoff.exceptions.BadRequestException;
import com.mikeandike.handoff.exceptions.ErrorResponse;
import com.mikeandike.handoff.exceptions.NotFoundException;
import com.mikeandike.handoff.exceptions.PayloadTooLargeException;
import com.mikeandike.handoff.exceptions.PeerUnavailableException;
import com.mikeandike.handoff.model.DeviceStore;
import com.mikeandike.handoff.model.ErrorSource;
import com.mikeandike.handoff.model.Transfer;
import com.mikeandike.handoff.model.TransferState;
import com.mikeandike.handoff.network.MultiDeviceDiscovery;
import com.mikeandike.handoff.network.MultiDeviceDiscovery.PeerInfo;

import jakarta.annotation.PreDestroy;

@Service
public class TransferService {
    private static final Logger log = LoggerFactory.getLogger(TransferService.class);

    // How long the receiver has to accept or decline
    private static final Duration DECISION_TIMEOUT = Duration.ofSeconds(60);
    // A bit longer than DECISION_TIMEOUT, so we hear the receiver's "expired" instead of timing out first
    private static final Duration OFFER_REQUEST_TIMEOUT = DECISION_TIMEOUT.plusSeconds(15);
    // How long the reciever has to respond that they heard our failure notification.
    private static final Duration NOTIFY_ANSWER_TIMEOUT = Duration.ofSeconds(5);
    private static final Duration CONNECT_TIMEOUT = Duration.ofSeconds(5);
    // How long finished transfers stay visible to /status
    private static final Duration FINISHED_RETENTION = Duration.ofMinutes(5);
    // An accepted transfer whose file never gets sent is failed after this long
    private static final Duration ACCEPTED_TIMEOUT = Duration.ofMinutes(10);
    // An active transfer whose file never gets sent fails after this long
    // The amount of time we let bytes not increase before assuming its stuck
    private static final Duration TRANSFER_PROGRESS_TIMEOUT = Duration.ofMinutes(1); 

    private static final Pattern CONTENT_RANGE_PATTERN = Pattern.compile("bytes (\\d+)-(\\d+)/(\\d+)");

    private final MultiDeviceDiscovery discovery;
    private final DeviceStore deviceStore;
    private final Path downloadDir;
    private final long maxFileSize;
    private final long maxTextSize;


    private final RestClient offerClient;  // Offers wait for the receiver's answer, so they get a read timeout.
    private final RestClient uploadClient; // Uploads can legitimately take a long time, so they only get a connect timeout.
    private final RestClient notifyClient; // Notify should get a response immedietely, so if no response, give up.

    // Runs outgoing offers and notifications in the background so /start can return right away
    private final ExecutorService backgroundExecutor = Executors.newVirtualThreadPerTaskExecutor();

    // Takes TranferId, returns Transfer
    private final Map<String, Transfer> transfers = new ConcurrentHashMap<>();

    // Stores a TransferID, filePath in order to keep track of what transfers "own" what filename when receiving
    private final Map<String, String> claimedFiles = new ConcurrentHashMap<>();

    public TransferService(MultiDeviceDiscovery discovery,
                           DeviceStore deviceStore,
                           @Value("${handoff.download-dir}") String downloadDir,
                           @Value("${spring.servlet.multipart.max-file-size}") String maxFileSize,
                           @Value("${handoff.max-text-size}") String maxTextSize) {
        this.discovery = discovery;
        this.deviceStore = deviceStore;
        this.downloadDir = Path.of(downloadDir);
        this.maxFileSize = DataSize.parse(maxFileSize).toBytes();
        this.maxTextSize = DataSize.parse(maxTextSize).toBytes();

        HttpClient http = HttpClient.newBuilder()
            .version(HttpClient.Version.HTTP_1_1)
            .connectTimeout(CONNECT_TIMEOUT)
            .build();

        JdkClientHttpRequestFactory offerFactory = new JdkClientHttpRequestFactory(http);
        JdkClientHttpRequestFactory notifyFactory = new JdkClientHttpRequestFactory(http);
        offerFactory.setReadTimeout(OFFER_REQUEST_TIMEOUT);
        notifyFactory.setReadTimeout(NOTIFY_ANSWER_TIMEOUT);

        this.offerClient = RestClient.builder().requestFactory(offerFactory).build();
        this.uploadClient = RestClient.builder().requestFactory(new JdkClientHttpRequestFactory(http)).build();
        this.notifyClient = RestClient.builder().requestFactory(notifyFactory).build();
    }

    @PreDestroy
    void shutdown() {
        // Cleanup partial files

        // Find transfers that are not outgoing
        List<TransferView> incomingTransfers = getIncomingTransfers();

        for (TransferView t : incomingTransfers) {
            Transfer transfer = requireTransfer(t.transferId());
            cleanupFile(transfer);
        }

        backgroundExecutor.shutdownNow();
    }

    // --- Sending side ---

    /**
     * Creates an outgoing transfer in PENDING and sends the offer in the background.
     * The UI polls /status to see the receiver's answer.
     */
    public TransferView startTextTransfer(StartTextTransferRequest req) {
        if (req == null) throw new BadRequestException("Request body is required");
        if (isBlank(req.deviceId())) throw new BadRequestException("deviceId is required");
        if (isBlank(req.text())) throw new BadRequestException("text is required");
        
        // Convert the text characters into bytes
        int bytes = req.text().getBytes(StandardCharsets.UTF_8).length;

        if (bytes > maxTextSize) {
            throw new PayloadTooLargeException("Text is " + humanSize(bytes) + " which is over the " + humanSize(maxTextSize) + " limit.");
        }

        PeerInfo peer = requirePeer(req.deviceId());
        DeviceInfo me = DeviceInfo.from(deviceStore.getDevice());


        String transferId = UUID.randomUUID().toString();
        Transfer transfer = new Transfer(transferId, peer.info().id(), peer.info().alias(), peer.info().number(),
            null, null, true, "TEXT", req.text().length());
        transfers.put(transferId, transfer);

        TransferRequest offer = new TransferRequest(transferId, me.id(), me.alias(), me.number(),
            null, null, req.text().length(), "TEXT", null);
        backgroundExecutor.submit(() -> sendOffer(transfer, peer, offer, req.text()));

        return toView(transfer);
    }

    /**
     * Creates an outgoing transfer in PENDING and sends the offer in the background.
     * The UI polls /status to see the receiver's answer.
     */
    public TransferView startTransfer(StartTransferRequest req) {
        if (req == null) throw new BadRequestException("Request body is required");
        if (isBlank(req.deviceId())) throw new BadRequestException("deviceId is required");
        if (isBlank(req.fileName())) throw new BadRequestException("fileName is required");
        if (req.fileSize() == null) throw new BadRequestException("fileSize is required");
        if (req.fileSize() < 0) throw new BadRequestException("fileSize can't be negative");
        if (req.fileSize() == 0) throw new BadRequestException("fileSize cannot be 0");
        if (req.fileSize() > maxFileSize) {
            throw new PayloadTooLargeException(req.fileName() + " is " + humanSize(req.fileSize())
                + ", which is over the " + humanSize(maxFileSize) + " limit");
        }

        PeerInfo peer = requirePeer(req.deviceId());
        DeviceInfo me = DeviceInfo.from(deviceStore.getDevice());

        String transferId = UUID.randomUUID().toString();
        Transfer transfer = new Transfer(transferId, peer.info().id(), peer.info().alias(), peer.info().number(),
            req.fileName(), req.fileSize(), true, "FILE", null);
        transfers.put(transferId, transfer);

        TransferRequest offer = new TransferRequest(transferId, me.id(), me.alias(), me.number(),
            req.fileName(), req.fileSize(), null, "FILE", null);
        backgroundExecutor.submit(() -> sendOffer(transfer, peer, offer, null));

        return toView(transfer);
    }

    private void sendOffer(Transfer transfer, PeerInfo peer, TransferRequest offer, String text) {
        try {
            TransferDecision decision = offerClient.post()
                .uri(peerUrl(peer, "/api/peer/transfer/request"))
                .contentType(MediaType.APPLICATION_JSON)
                .body(offer)
                .retrieve()
                .body(TransferDecision.class);

            if (decision == null || decision.state() == null) {
                transfer.fail(transfer.getPeerAlias() + " sent an invalid response", ErrorSource.LOCAL);
                return;
            }
            switch (decision.state()) {
                case ACCEPTED -> {
                    transfer.transition(TransferState.PENDING, TransferState.ACCEPTED);
                    // If it is a text type, send it over now.
                    if (offer.type().equals("TEXT")){
                        sendText(transfer.getTransferId(), text);
                    }
                } 
                case EXPIRED -> transfer.finishError(TransferState.EXPIRED, transfer.getPeerAlias() + " didn't respond in time", ErrorSource.LOCAL);
                default -> transfer.finishError(TransferState.DECLINED, decision.reason(), ErrorSource.PEER);
            }
        } catch (Exception e) {
            log.warn("Offer {} to {} failed", transfer.getTransferId(), transfer.getPeerAlias(), e);
            transfer.fail(describePeerFailure(transfer, e), ErrorSource.LOCAL);
        } finally {
            // Never leave the transfer stuck in PENDING, even on an Error
            if (transfer.getState() == TransferState.PENDING) {
                transfer.fail("Unexpected error while sending the offer", ErrorSource.LOCAL);
            }
        }
    }

    private void sendText(String transferId, String text){
        Transfer transfer = requireTransfer(transferId);
        if (transfer.getType().equals("FILE")) throw new IllegalStateException("Transfer is a FILE transfer, does not take text.");
        if (!transfer.isOutgoing()) throw new IllegalStateException("Transfer " + transferId + " is incoming, not outgoing");
        if (isBlank(text)) throw new BadRequestException("Text can not be empty.");

        PeerInfo peer = discovery.getPeerInfo(transfer.getPeerDeviceId());
        if (peer == null) throw new NotFoundException(transfer.getPeerAlias() + " isn't on the network right now");

        // two /send calls for the same transfer can't both start
        if (!transfer.transition(TransferState.ACCEPTED, TransferState.TRANSFERRING)) {
            throw new IllegalStateException("Transfer not ready to send: " + transferId + " is " + transfer.getState());
        }

        // post to uploadClient peer/transfer
        try {
            uploadClient.post()
                .uri(peerUrl(peer, "/api/peer/transfer/" + transferId + "/upload-text"))
                .contentType(new MediaType(MediaType.TEXT_PLAIN, StandardCharsets.UTF_8))
                .body(text)
                .retrieve()
                .toBodilessEntity();

            transfer.transition(TransferState.TRANSFERRING, TransferState.COMPLETE);
            transfer.setCompletedAt();
        } catch (RestClientException e) {
            String reason = describePeerFailure(transfer, e);
            transfer.fail(reason, ErrorSource.LOCAL);
            throw new PeerUnavailableException(reason, e);
        } catch (Exception e) {
            transfer.fail("Couldn't read the file on this device", ErrorSource.LOCAL);
            throw new RuntimeException("Failed to send file for transfer " + transferId, e);
        } finally {
            // Never leave the transfer stuck in TRANSFERRING, even on an Error
            if (transfer.getState() == TransferState.TRANSFERRING) {
                transfer.fail("Unexpected error while sending the file", ErrorSource.LOCAL);
            }

            // Notify the receiver if sending has failed
            if (transfer.getState() == TransferState.FAILED) {
                  backgroundExecutor.submit(() -> sendFailureNotification(transfer, peer));
            }
        }
    }

    public void sendFile(String transferId, MultipartFile file) {
        Transfer transfer = requireTransfer(transferId);
        if (transfer.getType().equals("TEXT")) throw new IllegalStateException("Transfer is a TEXT transfer, does not take a file.");
        if (!transfer.isOutgoing()) throw new IllegalStateException("Transfer " + transferId + " is incoming, not outgoing");
        if (file.getSize() != transfer.getFileSize()) {
            throw new BadRequestException("File is " + file.getSize() + " bytes but the offer said "
                + transfer.getFileSize() + " bytes");
        }
        PeerInfo peer = discovery.getPeerInfo(transfer.getPeerDeviceId());
        if (peer == null) throw new NotFoundException(transfer.getPeerAlias() + " isn't on the network right now");

        // Atomic, so two /send calls for the same transfer can't both start
        if (!transfer.transition(TransferState.ACCEPTED, TransferState.TRANSFERRING)) {
            throw new IllegalStateException("Transfer not ready to send: " + transferId + " is " + transfer.getState());
        }

        // Break file into bytes and send it in pieces
        try {
            int chunkSize = 1024 * 1024; // 1 MB chunks
            byte[] buffer = new byte[chunkSize]; // Buffer of 1 MB

            try (InputStream inputStream = file.getInputStream()){
                int bytesRead;
                long offset = 0;

                while ((bytesRead = inputStream.read(buffer)) != -1) {
                    byte[] chunk = (bytesRead == chunkSize) ? buffer : Arrays.copyOf(buffer, bytesRead);

                    long rangeEnd = offset + bytesRead - 1;
                    String contentRange = String.format("bytes %d-%d/%d", offset, rangeEnd, file.getSize());

                     uploadClient.post()
                        .uri(peerUrl(peer, "/api/peer/transfer/" + transferId + "/upload"))
                        .contentType(MediaType.APPLICATION_OCTET_STREAM)
                        .header(HttpHeaders.CONTENT_RANGE, contentRange)
                        .header("X-File-Name", safeName(file.getOriginalFilename()))
                        .body(chunk)
                        .retrieve()
                        .toBodilessEntity();

                    offset += bytesRead;
                    transfer.addBytes(bytesRead);
                }
            }
            transfer.transition(TransferState.TRANSFERRING, TransferState.COMPLETE);
            transfer.setCompletedAt();
        } catch (RestClientException e) {
            String reason = describePeerFailure(transfer, e);
            transfer.fail(reason, ErrorSource.LOCAL);
            throw new PeerUnavailableException(reason, e);
        } catch (Exception e) {
            transfer.fail("Couldn't read the file on this device", ErrorSource.LOCAL);
            throw new RuntimeException("Failed to send file for transfer " + transferId, e);
        } finally {
            // Never leave the transfer stuck in TRANSFERRING, even on an Error
            if (transfer.getState() == TransferState.TRANSFERRING) {
                transfer.fail("Unexpected error while sending the file", ErrorSource.LOCAL);
            }

            // Notify the receiver if sending has failed
            if (transfer.getState() == TransferState.FAILED) {
                  backgroundExecutor.submit(() -> sendFailureNotification(transfer, peer));
            }
        }
    }

    private void sendFailureNotification(Transfer transfer, PeerInfo peer) {
        String transferId = transfer.getTransferId(); // Grab the transfer ID
        try {
            notifyClient.post()
            .uri(peerUrl(peer, "/api/peer/transfer/" + transferId + "/transfer-failed"))
            .contentType(new MediaType(MediaType.TEXT_PLAIN, StandardCharsets.UTF_8))
            .body(transfer.getError())
            .retrieve()
            .toBodilessEntity();
        } catch (Exception e) {
            // Best effort: Try to send, if it fails, just ignore
            log.warn("Was unable to notify peer that transfer failed: " + e);
        } 
    }

    // --- Receiving side ---

    /** Called when a peer fails to send us a transfer. */
    public void handleFailedTransfer(String transferId, String reason) {
        Transfer transfer = requireTransfer(transferId);
        if (transfer.isOutgoing()) throw new IllegalStateException("Transfer " + transferId + " is outgoing, not incoming");

        // Fail the transfer on our side.
        transfer.fail(reason, ErrorSource.PEER);

        // Cleanup the file
        cleanupFile(transfer);
    }

    /** Called when a peer offers us a transfer. Waits for the local user's answer. */
    public TransferDecision awaitDecision(TransferRequest req) {
        if (req == null) throw new BadRequestException("Request body is required");
        if (isBlank(req.type())) throw new BadRequestException("Type is required");
        if (isBlank(req.transferId())) throw new BadRequestException("transferId is required");
        if (isBlank(req.fromDeviceId())) throw new BadRequestException("fromDeviceId is required");
        if (isBlank(req.fileName()) && req.type().equals("FILE")) throw new BadRequestException("fileName is required");
        if (req.type().equals("FILE")){
            if (req.fileSize() == null || req.fileSize() < 0) throw new BadRequestException("fileSize is required and must be positive");

            if (req.fileSize() > maxFileSize) {
                return new TransferDecision(TransferState.DECLINED,
                    "File is over the receiver's " + humanSize(maxFileSize) + " limit");
            }
        }

        // Convert the text characters into bytes
        if (req.type().equals("TEXT")){
            if (req.textLength() == null || req.textLength() == 0) throw new BadRequestException("Text must have more than 0 characters");
            if (req.textLength() > maxTextSize) {
                return new TransferDecision(TransferState.DECLINED,
                    "Text is over the receiver's " + humanSize(maxTextSize) + " limit");
            }
        }
        
        String alias = isBlank(req.fromAlias()) ? "Unknown device" : req.fromAlias();

        Transfer transfer = new Transfer(req.transferId(), req.fromDeviceId(), alias, req.fromNumber(),
            req.fileName(), req.fileSize(), false, req.type(), req.textLength());
        if (transfers.putIfAbsent(req.transferId(), transfer) != null) {
            throw new IllegalStateException("Transfer " + req.transferId() + " already exists");
        }

        Boolean answer;
        try {
            answer = transfer.getDecision().get(DECISION_TIMEOUT.toSeconds(), TimeUnit.SECONDS);
        } catch (TimeoutException e) {
            // complete(null) only wins if the user hasn't answered at this exact moment
            transfer.getDecision().complete(null);
            answer = transfer.getDecision().getNow(null);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            transfer.getDecision().complete(null);
            transfer.fail("Interrupted while waiting for an answer", ErrorSource.LOCAL);
            return new TransferDecision(TransferState.DECLINED, "Receiver shut down");
        } catch (ExecutionException e) {
            transfer.fail("Unexpected error while waiting for an answer", ErrorSource.LOCAL);
            return new TransferDecision(TransferState.DECLINED, "Receiver error");
        }

        if (answer == null) {
            transfer.finishError(TransferState.EXPIRED, "No response within " + DECISION_TIMEOUT.toSeconds() + " seconds", ErrorSource.LOCAL);
            return new TransferDecision(TransferState.EXPIRED, null);
        }
        if (answer) {
            transfer.transition(TransferState.PENDING, TransferState.ACCEPTED);
            return new TransferDecision(TransferState.ACCEPTED, null);
        }
        transfer.finishError(TransferState.DECLINED, null, ErrorSource.LOCAL);
        return new TransferDecision(TransferState.DECLINED, null);
    }

    /** Called by the UI when the user clicks accept or decline. */
    public void respond(String transferId, Boolean accepted) {
        if (accepted == null) throw new BadRequestException("accepted is required (true or false)");
        Transfer transfer = requireTransfer(transferId);
        if (transfer.isOutgoing()) throw new IllegalStateException("Can't respond to your own offer: " + transferId);
        // complete() returns false if the offer already expired or was answered
        if (transfer.getState() != TransferState.PENDING || !transfer.getDecision().complete(accepted)) {
            throw new IllegalStateException("Transfer is no longer pending: " + transferId);
        }
    }

    public void receiveText(String transferId, String text){
        Transfer transfer = requireTransfer(transferId);
        if (transfer.isOutgoing()) throw new IllegalStateException("Transfer " + transferId + " is outgoing, not incoming");
        if (transfer.getState() != TransferState.ACCEPTED && transfer.getState() != TransferState.TRANSFERRING) {
            throw new IllegalStateException("Transfer not ready to Receive: " + transferId + " is " + transfer.getState() + " Error: " + transfer.getError());
        }

        // Transition to TRANSFERRING
        transfer.transition(TransferState.ACCEPTED, TransferState.TRANSFERRING);

        // Set our text
        transfer.setText(text);

        transfer.setCompletedAt();
        transfer.transition(TransferState.TRANSFERRING, TransferState.COMPLETE);
    }

    public void receiveFile(String transferId, String contentRange, String fileName, byte[] chunkData) {
        Transfer transfer = requireTransfer(transferId);
        if (transfer.isOutgoing()) throw new IllegalStateException("Transfer " + transferId + " is outgoing, not incoming");
        if (transfer.getState() != TransferState.ACCEPTED && transfer.getState() != TransferState.TRANSFERRING) {
            throw new IllegalStateException("Transfer not ready to Receive: " + transferId + " is " + transfer.getState() + " Error: " + transfer.getError());
        }

        // Transition to TRANSFERRING immedietly
        transfer.transition(TransferState.ACCEPTED, TransferState.TRANSFERRING);

        try {
            // Piece together byte buffer

            // Make sure the contentRange passed in matches our pattern
            Matcher matcher = CONTENT_RANGE_PATTERN.matcher(contentRange);
            if (!matcher.matches()){
                throw new RuntimeException("Invalid Content-Range header");
            }

            long rangeStart = Long.parseLong(matcher.group(1));
            long rangeEnd = Long.parseLong(matcher.group(2));
            long totalSize = Long.parseLong(matcher.group(3));

            String safeFileName = safeName(fileName);

            String savedAs = saveToDownloads(chunkData, safeFileName, rangeStart, transferId);

            transfer.addBytes((rangeEnd + 1) - rangeStart);
            // Check if it was the final byte range
            boolean isComplete = (rangeEnd + 1) == totalSize;
            if (isComplete){
                claimedFiles.remove(transferId);
                transfer.transition(TransferState.TRANSFERRING, TransferState.COMPLETE);
                // Set the completed time to Instant.now()
                transfer.setCompletedAt();
                transfer.setSavedAs(savedAs);
            }
        } catch (BadRequestException e) {
            throw e;
        } catch (Exception e) {
            transfer.fail("Couldn't save the file on this device", ErrorSource.LOCAL);
            cleanupFile(transfer);
            throw new RuntimeException("Failed to write incoming file for transfer " + transferId, e);
        } finally {
            if (transfer.getState() != TransferState.TRANSFERRING && transfer.getState() != TransferState.ACCEPTED) {
                transfer.fail("Unexpected error while saving the file", ErrorSource.LOCAL);
            }
        }
    }

    // --- Queries ---

    /** Offers waiting for this user's decision. */
    public List<TransferView> getPendingIncoming() {
        return transfers.values().stream()
            .filter(t -> !t.isOutgoing() && t.getState() == TransferState.PENDING)
            .sorted(Comparator.comparing(Transfer::getCreatedAt))
            .map(this::toView)
            .toList();
    }

    /** Gets any incoming transfers regardless of state */
    public List<TransferView> getIncomingTransfers(){
        return transfers.values().stream()
            .filter(t -> !t.isOutgoing())
            .sorted(Comparator.comparing(Transfer::getCreatedAt))
            .map(this::toView)
            .toList();
    }

    /** Every transfer this device still knows about, newest first. */
    public List<TransferView> getAllTransfers() {
        return transfers.values().stream()
            .sorted(Comparator.comparing(Transfer::getCreatedAt).reversed())
            .map(this::toView)
            .toList();
    }

    public TransferView getTransfer(String transferId) {
        return toView(requireTransfer(transferId));
    }

    // --- Cleanup ---

    @Scheduled(fixedRate = 30_000)
    public void sweepTransfers() {
        Instant now = Instant.now();

        // An accepted transfer whose file never arrives would otherwise wait forever
        transfers.values().forEach(t -> {
            if (t.getState() == TransferState.ACCEPTED && t.getUpdatedAt().isBefore(now.minus(ACCEPTED_TIMEOUT))) {
                t.fail(t.isOutgoing() ? "The file was never sent" : t.getPeerAlias() + " never sent the file", ErrorSource.LOCAL);
            }
            if (t.getState() == TransferState.TRANSFERRING) {
                // If the timestamp is past 60 seconds with no bytes transferred, its stuck
                if (now.isAfter(t.getUpdatedAt().plus(TRANSFER_PROGRESS_TIMEOUT))) {
                    t.fail("The sender stopped sending bytes", ErrorSource.LOCAL);
                    cleanupFile(t);
                }   
            }
        });

        transfers.values().removeIf(t ->
            t.getState().isFinished() && t.getUpdatedAt().isBefore(now.minus(FINISHED_RETENTION)));
    }

    // --- Helpers ---

    private void cleanupFile(Transfer t) {
        try {
            // Get the path from our known transfers
            String claimedPath = claimedFiles.get(t.getTransferId());
            if (claimedPath == null){
                // this transfer is not in progress, ignore it
                return;
            }
            Path filePath = Path.of(claimedPath);
            Files.deleteIfExists(filePath);

            // Remove from claimedFiles
            claimedFiles.remove(t.getTransferId());
        } catch (IOException e) {
            log.warn("Error deleting partial file for transfer: " + t.getTransferId() + " Error: " + e);
        } catch (Exception e){
            log.warn("Error deleting partial file for transfer: " + t.getTransferId() + " Error: " + e);
        }
    }

    private Transfer requireTransfer(String transferId) {
        Transfer t = transfers.get(transferId);
        if (t == null) throw new NotFoundException("Unknown transfer: " + transferId);
        return t;
    }

    private PeerInfo requirePeer(String deviceId) {
        PeerInfo peer = discovery.getPeerInfo(deviceId);
        if (peer == null) throw new NotFoundException("Peer not found: " + deviceId);
        return peer;
    }

    private TransferView toView(Transfer t) {
        return new TransferView(t.getTransferId(), t.getPeerDeviceId(), t.getPeerAlias(), t.getPeerNumber(),
            t.getFileName(), t.getFileSize(), t.getState().name(), t.getBytesTransferred(),
            t.isOutgoing(), t.getError(), t.getCreatedAt(), t.getUpdatedAt(), t.getCompletedAt(), t.getSavedAs(), t.getType(), t.getTextLength(), t.getText(), t.getErrorSource());
    }

    /** Turns an exception from calling a peer into a message the UI can show. */
    private String describePeerFailure(Transfer transfer, Exception e) {
        String alias = transfer.getPeerAlias();
        if (e instanceof RestClientResponseException re) {
            String peerMessage = null;
            try {
                ErrorResponse body = re.getResponseBodyAs(ErrorResponse.class);
                if (body != null) peerMessage = body.message();
            } catch (Exception ignored) {
                // Not our error format, fall back to the status code
            }
            if (re.getStatusCode().is4xxClientError()) {
                return alias + " rejected the transfer: "
                    + (peerMessage != null ? peerMessage : "HTTP " + re.getStatusCode().value());
            }
            return alias + " ran into an error receiving the transfer";
        }
        if (e instanceof ResourceAccessException) {
            return alias + " went offline";
        }
        return "Couldn't reach " + alias;
    }

    /**
     * Saves the file without overwriting anything: report.zip, then report (1).zip, report (2).zip, ...
     * The name is reserved with createFile, which fails atomically if the file already exists.
     */
    private String saveToDownloads(byte[] chunkData, String name, long rangeStart, String transferId) throws IOException {
        Files.createDirectories(downloadDir);

        String claimedPath = claimedFiles.get(transferId);
        if (claimedPath != null) {
            writeToFile(rangeStart, chunkData, claimedPath, transferId);
            return Path.of(claimedPath).getFileName().toString();
        }

        int dot = name.lastIndexOf('.');
        String stem = dot > 0 ? name.substring(0, dot) : name;
        String ext = dot > 0 ? name.substring(dot) : "";

        for (int i = 0; i < 10_000; i++) {
            String fileName;
            if (i == 0) {
                fileName = name;
            } else {
                fileName = stem + " (" + i + ")" + ext;
            }
            String target = downloadDir.resolve(fileName).toString();

            if (Files.exists(Path.of(target))){
                continue; // Someone else's file, try again
            } 
            claimedFiles.put(transferId, target);
            writeToFile(rangeStart, chunkData, target, transferId);
            return fileName;
        }
        throw new IOException("Too many files named " + name + " in " + downloadDir);
    }

    /**
     * Turns a sender-supplied file name into something safe to write inside downloadDir.
     * Strips any directory parts (both / and \), and falls back to "untitled" for names
     * that would point at a directory instead of a file (".", "..", "/", blank).
     */
    private String safeName(String name) {
        if (name == null) return "untitled";

        // Keep only the last segment, treating both separators as path breaks on every OS
        String base = name.substring(Math.max(name.lastIndexOf('/'), name.lastIndexOf('\\')) + 1);

        // Drop control characters (including NUL, which makes Path.of throw)
        base = base.replaceAll("\\p{Cntrl}", "").strip();

        if (base.isEmpty() || base.equals(".") || base.equals("..")) return "untitled";
        return base;
    }

    private void writeToFile(long rangeStart, byte[] chunkData, String target, String transferId) throws IOException {
        try (RandomAccessFile raf = new RandomAccessFile(target, "rw")) {
            // Write to file in bytes
            raf.seek(rangeStart);
            raf.write(chunkData);
        }
        catch (IOException e) {
            Files.deleteIfExists(Path.of(target));
            claimedFiles.remove(transferId);
            throw new IOException("Error writing to RAF: " + e);
        }
    }

    private String peerUrl(PeerInfo peer, String path) {
        return "http://" + peer.ip() + ":" + peer.port() + path;
    }

    private static boolean isBlank(String s) {
        return s == null || s.isBlank();
    }

    /** 11811160064 -> "11 GB" */
    static String humanSize(long bytes) {
        String[] units = {"B", "KB", "MB", "GB", "TB"};
        double value = bytes;
        int i = 0;
        while (value >= 1024 && i < units.length - 1) {
            value /= 1024;
            i++;
        }
        return value == Math.floor(value)
            ? String.format("%d %s", (long) value, units[i])
            : String.format("%.1f %s", value, units[i]);
    }
}
