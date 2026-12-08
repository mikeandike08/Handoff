package com.mikeandike.handoff.model;

import java.time.Instant;
import java.util.concurrent.CompletableFuture;

/**
 * One file transfer, from the point of view of this device (outgoing = we are sending).
 * State changes are synchronized so a background task, a request thread and the sweeper
 * can't overwrite each other's changes.
 */
public class Transfer {
    private final String transferId;
    private final String peerDeviceId;
    private final String peerAlias;
    private final int peerNumber;
    private final String fileName;
    private final Long fileSize;
    private final String createdAt;
    private String completedAt;
    private final boolean outgoing;

    private final Integer textLength;
    private String text;
    private final String type;

    // The final file name (Could be saved as file(1).zip)
    private String savedAs;

    // Receiving side only: completed with the user's answer, or null if the offer expired
    private final CompletableFuture<Boolean> decision = new CompletableFuture<>();

    private TransferState state = TransferState.PENDING;
    private String error;
    private ErrorSource errorSource;
    private Instant updatedAt;
    private volatile long bytesTransferred;

    public Transfer(String transferId, String peerDeviceId, String peerAlias, int peerNumber,
                    String fileName, Long fileSize, boolean outgoing, String type, Integer textLength) {
        this.transferId = transferId;
        this.peerDeviceId = peerDeviceId;
        this.peerAlias = peerAlias;
        this.peerNumber = peerNumber;
        this.fileName = fileName;
        this.fileSize = fileSize;
        this.outgoing = outgoing;
        Instant now = Instant.now();
        this.createdAt = now.toString();
        this.updatedAt = now;
        this.textLength = textLength;
        this.type = type;
    }

    /** Moves to {@code next} only if the transfer is currently in {@code expected}. */
    public synchronized boolean transition(TransferState expected, TransferState next) {
        if (state != expected) return false;
        state = next;
        updatedAt = Instant.now();
        return true;
    }

    /** Ends the transfer with an optional reason. Does nothing if it already finished. */
    public synchronized void finishError(TransferState finalState, String reason, ErrorSource source) {
        if (state.isFinished()) return;
        state = finalState;
        error = reason;
        errorSource = (reason == null) ? null : source;
        updatedAt = Instant.now();
        completedAt = Instant.now().toString();
    }

    public void setCompletedAt() {
        completedAt = Instant.now().toString();
    }

    public void fail(String reason, ErrorSource source) {
        finishError(TransferState.FAILED, reason, source);
    }
    
    public void setSavedAs(String savedName) {
        savedAs = savedName;
    }

    public void setText(String t){
        this.text = t;
    }

    public void addBytes(long n) 
    { 
        this.bytesTransferred += n; 
        if (n > 0) {
            this.updatedAt = Instant.now();
        }
    }

    public synchronized TransferState getState() { return state; }
    public synchronized String getError() { return error; }
    public synchronized String getErrorSource() {return errorSource == null ? null : errorSource.name();}
    public synchronized Instant getUpdatedAt() { return updatedAt; }

    public String getTransferId() { return transferId; }
    public String getPeerDeviceId() { return peerDeviceId; }
    public String getPeerAlias() { return peerAlias; }
    public int getPeerNumber() { return peerNumber; }
    public String getFileName() { return fileName; }
    public Long getFileSize() { return fileSize; }
    public String getCreatedAt() { return createdAt; }
    public boolean isOutgoing() { return outgoing; }
    public long getBytesTransferred() { return bytesTransferred; }
    public CompletableFuture<Boolean> getDecision() { return decision; }
    public String getCompletedAt() { return completedAt; }
    public String getSavedAs() { return savedAs; }
    public String getType() { return type; }
    public Integer getTextLength() { return textLength; }
    public String getText() { return text; }
}
