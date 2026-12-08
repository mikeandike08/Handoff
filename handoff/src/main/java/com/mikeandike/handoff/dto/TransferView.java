package com.mikeandike.handoff.dto;
import java.time.Instant;

import io.swagger.v3.oas.annotations.media.Schema;

public record TransferView(
    String transferId,
    @Schema(description = "ID of the other device") String peerDeviceId,
    @Schema(description = "Alias of the other device", example = "Soggy Waffle") String peerAlias,
    @Schema(description = "Number of the other device", example = "4070") int peerNumber,
    @Schema(nullable=true) String fileName,
    @Schema(nullable=true) Long fileSize,
    @Schema(allowableValues = {"PENDING", "ACCEPTED", "TRANSFERRING", "COMPLETE", "DECLINED", "EXPIRED", "FAILED"}) String state,
    @Schema(description="The amount of bytes that have been transferred from/to a device. Updates every 1MB chunk") long bytesTransferred,
    boolean outgoing,
    @Schema(description = "Why the transfer failed, declined or expired. null otherwise", example = "Soggy Waffle went offline") String error,
    String createdAt,
    Instant updatedAt,
    @Schema(description="The time the transfer was completed, doesn't necessarily mean it was successful.", nullable=true) String completedAt,
    @Schema(description="The name the file was saved as", example="text (1).txt", nullable=true) String savedAs,
    @Schema(description="The type of transfer", allowableValues={"TEXT", "FILE"}) String type,
    @Schema(description="The text snippet length", nullable=true) Integer textLength,
    @Schema(description="The text Snippet", nullable=true) String text,
    @Schema(description="If the error came locally or from the other device", allowableValues={"LOCAL", "PEER"}, nullable=true) String errorSource
){}
