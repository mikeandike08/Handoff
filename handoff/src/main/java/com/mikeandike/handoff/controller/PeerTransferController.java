package com.mikeandike.handoff.controller;

import org.springframework.http.HttpHeaders;
import org.springframework.http.MediaType;
import org.springframework.http.ResponseEntity;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestHeader;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

import com.mikeandike.handoff.dto.TransferDecision;
import com.mikeandike.handoff.dto.TransferRequest;
import com.mikeandike.handoff.service.TransferService;

import io.swagger.v3.oas.annotations.Operation;

@RestController 
@RequestMapping(value="/api/peer/transfer", produces = MediaType.APPLICATION_JSON_VALUE)
public class PeerTransferController {
    private final TransferService transferService;

    public PeerTransferController(TransferService transferService){
        this.transferService = transferService;
    }

    @Operation(summary = "Receive a transfer offer from another device",
        description="Called by a peer's backend, not by a browser. Blocks until this device's user responds or 60 seconds pass, then returns the decision to the caller."
    )
    @PostMapping(value = "/request", consumes = MediaType.APPLICATION_JSON_VALUE)
    public TransferDecision request(@RequestBody TransferRequest body){
        return transferService.awaitDecision(body);
    }

    @Operation(
        summary = "Receive file bytes for an accepted transfer",
        description = "Called by a peer’s backend after its offer was accepted. The peer uploads the file bytes here; this device writes them to its download directory."
    )
    @PostMapping(value = "/{transferId}/upload", consumes=MediaType.APPLICATION_OCTET_STREAM_VALUE)
    public ResponseEntity<Void> receiveUpload(
        @PathVariable String transferId, 
        @RequestHeader(HttpHeaders.CONTENT_RANGE) String contentRange,
        @RequestHeader(value = "X-File-Name", defaultValue="uploaded-file.bin") String fileName,
        @RequestBody byte[] chunkData){
        transferService.receiveFile(transferId, contentRange, fileName, chunkData);
        return ResponseEntity.ok().build();
    }

    @Operation (
        summary= "Receive text snippets from a transfer"
    )
    @PostMapping(value = "/{transferId}/upload-text", consumes=MediaType.TEXT_PLAIN_VALUE)
    public ResponseEntity<Void> receiveText(
        @PathVariable String transferId,
        @RequestBody String text
    ) {
        transferService.receiveText(transferId, text);
        return ResponseEntity.ok().build();
    }

    @Operation (
        summary = "Sender failed to send a transfer"
    )
    @PostMapping(value = "/{transferId}/transfer-failed", consumes=MediaType.TEXT_PLAIN_VALUE)
    public ResponseEntity<Void> transferFailed(
        @PathVariable String transferId,
        @RequestBody String reason
    ) {
        transferService.handleFailedTransfer(transferId, reason);
        return ResponseEntity.ok().build();
    }
}
