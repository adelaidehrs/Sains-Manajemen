#property copyright "Project 1 - Sains Manajemen"
#property version   "2.00"
#property strict
#property description "Swing breakout scalper with risk-based sizing, persistent per-level state, and combinable trailing stops."

#include <Trade/Trade.mqh>

enum ENUM_RISK_MODE
  {
   RISK_PERCENT_EQUITY = 0,
   RISK_FIXED_MONEY    = 1
  };

input group "General Settings"
input ENUM_TIMEFRAMES InpSignalTimeframe = PERIOD_M5;
input ulong           InpMagicNumber     = 26090701;
input int             InpDeviationPoints = 10;
input int             InpMaxSpreadPoints = 0;
input bool            InpOnePositionOnly = true;

input group "Swing Breakout"
input int             InpSwingBarsLeftRight = 3;
input int             InpBarsToScan         = 500;

input group "Risk Management"
input ENUM_RISK_MODE  InpRiskMode          = RISK_PERCENT_EQUITY;
input double          InpRiskPercent       = 1.0;
input double          InpRiskMoney         = 10.0;
input double          InpStopLossPercent   = 0.20;
input double          InpTakeProfitPercent = 0.40;

input group "Classical Trailing Stop"
input bool            InpUseClassicTrailing      = false;
input double          InpTrailingTriggerPercent  = 0.15;
input double          InpTrailingDistancePercent = 0.10;
input double          InpTrailingStepPercent     = 0.05;

input group "Moving Average Trailing Stop"
input bool            InpUseMATrailing   = false;
input int             InpMAPeriod        = 20;
input ENUM_MA_METHOD  InpMAMethod        = MODE_EMA;
input ENUM_TIMEFRAMES InpMATimeframe     = PERIOD_M5;
input int             InpMABufferPoints  = 0;

input group "Break Even Stop"
input bool            InpUseBreakEven            = false;
input double          InpBreakEvenTriggerPercent = 0.10;
input int             InpBreakEvenOffsetPoints   = 0;

input group "Persistent State"
input int             InpStateRetentionDays = 30;

CTrade g_trade;
int    g_maHandle = INVALID_HANDLE;
double g_lastAsk  = 0.0;
double g_lastBid  = 0.0;

struct SwingLevel
  {
   bool     valid;
   double   price;
   datetime time;
   int      shift;
  };

// --- Cached swing levels: recomputed only once per new signal-timeframe
//     bar, not on every tick. The breakout check itself still happens
//     every tick against g_lastAsk/g_lastBid so entry timing stays precise.
SwingLevel g_cachedHigh;
SwingLevel g_cachedLow;
bool       g_haveCachedLevels = false;
datetime   g_lastSignalBarTime = 0;

//+------------------------------------------------------------------+
//| Expert initialization                                            |
//+------------------------------------------------------------------+
int OnInit()
  {
   if(InpSwingBarsLeftRight < 1)
     {
      Print("Initialization failed: InpSwingBarsLeftRight must be at least 1.");
      return(INIT_PARAMETERS_INCORRECT);
     }

   if(InpBarsToScan < (InpSwingBarsLeftRight * 2 + 10))
     {
      Print("Initialization failed: InpBarsToScan is too small for the selected swing configuration.");
      return(INIT_PARAMETERS_INCORRECT);
     }

   if(InpStopLossPercent <= 0.0)
     {
      Print("Initialization failed: InpStopLossPercent must be greater than zero.");
      return(INIT_PARAMETERS_INCORRECT);
     }

   if(InpRiskMode == RISK_PERCENT_EQUITY && InpRiskPercent <= 0.0)
     {
      Print("Initialization failed: InpRiskPercent must be greater than zero.");
      return(INIT_PARAMETERS_INCORRECT);
     }

   if(InpRiskMode == RISK_FIXED_MONEY && InpRiskMoney <= 0.0)
     {
      Print("Initialization failed: InpRiskMoney must be greater than zero.");
      return(INIT_PARAMETERS_INCORRECT);
     }

   if(InpUseMATrailing)
     {
      if(InpMAPeriod < 1)
        {
         Print("Initialization failed: InpMAPeriod must be greater than zero.");
         return(INIT_PARAMETERS_INCORRECT);
        }

      g_maHandle = iMA(_Symbol,
                       InpMATimeframe,
                       InpMAPeriod,
                       0,
                       InpMAMethod,
                       PRICE_CLOSE);

      if(g_maHandle == INVALID_HANDLE)
        {
         PrintFormat("Initialization failed: Unable to create MA handle. Error=%d",
                     GetLastError());
         return(INIT_FAILED);
        }
     }

   g_trade.SetExpertMagicNumber((long)InpMagicNumber);
   g_trade.SetDeviationInPoints(InpDeviationPoints);
   g_trade.SetTypeFillingBySymbol(_Symbol);
   g_trade.SetAsyncMode(false);

   MqlTick tick;
   if(SymbolInfoTick(_Symbol, tick))
     {
      g_lastAsk = tick.ask;
      g_lastBid = tick.bid;
     }

   RemoveExpiredPersistentStates();

   // Prime the swing-level cache immediately so the EA is fully
   // functional right after attach/restart, without waiting for a
   // new bar to close.
   g_haveCachedLevels = FindLastSwingLevels(g_cachedHigh, g_cachedLow);
   g_lastSignalBarTime = iTime(_Symbol, InpSignalTimeframe, 0);

   PrintFormat("Swing Breakout Scalper initialized. Symbol=%s, Magic=%I64u, Signal timeframe=%s",
               _Symbol,
               InpMagicNumber,
               EnumToString(InpSignalTimeframe));

   return(INIT_SUCCEEDED);
  }

//+------------------------------------------------------------------+
//| Expert deinitialization                                          |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
  {
   if(g_maHandle != INVALID_HANDLE)
     {
      IndicatorRelease(g_maHandle);
      g_maHandle = INVALID_HANDLE;
     }
  }

//+------------------------------------------------------------------+
//| Returns true once per new bar on the signal timeframe            |
//+------------------------------------------------------------------+
bool IsNewSignalBar()
  {
   datetime t = iTime(_Symbol, InpSignalTimeframe, 0);
   if(t != 0 && t != g_lastSignalBarTime)
     {
      g_lastSignalBarTime = t;
      return(true);
     }
   return(false);
  }

//+------------------------------------------------------------------+
//| Main tick handler                                                |
//+------------------------------------------------------------------+
void OnTick()
  {
   MqlTick tick;
   if(!SymbolInfoTick(_Symbol, tick))
      return;

   ManageOpenPositions(tick);

   // Swing levels only change when a new bar closes - rescanning the
   // whole history every tick would be wasted work, so refresh the
   // cache only on a new bar (or if we never managed to compute one).
   if(IsNewSignalBar() || !g_haveCachedLevels)
      g_haveCachedLevels = FindLastSwingLevels(g_cachedHigh, g_cachedLow);

   if(!CanOpenNewPosition())
     {
      UpdatePreviousTickPrices(tick);
      return;
     }

   if(!IsSpreadAcceptable(tick))
     {
      UpdatePreviousTickPrices(tick);
      return;
     }

   if(!g_haveCachedLevels)
     {
      UpdatePreviousTickPrices(tick);
      return;
     }

   bool buyBreakout  = false;
   bool sellBreakout = false;

   if(g_cachedHigh.valid && !IsLevelTriggered(g_cachedHigh, true))
      buyBreakout = (g_lastAsk <= g_cachedHigh.price && tick.ask > g_cachedHigh.price);

   if(g_cachedLow.valid && !IsLevelTriggered(g_cachedLow, false))
      sellBreakout = (g_lastBid >= g_cachedLow.price && tick.bid < g_cachedLow.price);

   if(buyBreakout)
      TryOpenBuy(g_cachedHigh, tick);
   else if(sellBreakout)
      TryOpenSell(g_cachedLow, tick);

   UpdatePreviousTickPrices(tick);
  }

//+------------------------------------------------------------------+
//| Update latest observed bid and ask                               |
//+------------------------------------------------------------------+
void UpdatePreviousTickPrices(const MqlTick &tick)
  {
   g_lastAsk = tick.ask;
   g_lastBid = tick.bid;
  }

//+------------------------------------------------------------------+
//| Find most recent confirmed swing high and swing low              |
//+------------------------------------------------------------------+
bool FindLastSwingLevels(SwingLevel &lastHigh, SwingLevel &lastLow)
  {
   lastHigh.valid = false;
   lastHigh.price = 0.0;
   lastHigh.time  = 0;
   lastHigh.shift = -1;

   lastLow.valid = false;
   lastLow.price = 0.0;
   lastLow.time  = 0;
   lastLow.shift = -1;

   int barsRequired = InpBarsToScan + (InpSwingBarsLeftRight * 2) + 10;

   MqlRates rates[];
   ArraySetAsSeries(rates, true);

   int copied = CopyRates(_Symbol, InpSignalTimeframe, 0, barsRequired, rates);

   if(copied <= (InpSwingBarsLeftRight * 2 + 2))
      return(false);

   int firstCandidateShift = InpSwingBarsLeftRight + 1;
   int lastCandidateShift  = copied - InpSwingBarsLeftRight - 1;

   for(int shift = firstCandidateShift; shift <= lastCandidateShift; shift++)
     {
      if(!lastHigh.valid && IsSwingHigh(rates, copied, shift))
        {
         lastHigh.valid = true;
         lastHigh.price = NormalizeDouble(rates[shift].high, _Digits);
         lastHigh.time  = rates[shift].time;
         lastHigh.shift = shift;
        }

      if(!lastLow.valid && IsSwingLow(rates, copied, shift))
        {
         lastLow.valid = true;
         lastLow.price = NormalizeDouble(rates[shift].low, _Digits);
         lastLow.time  = rates[shift].time;
         lastLow.shift = shift;
        }

      if(lastHigh.valid && lastLow.valid)
         break;
     }

   return(lastHigh.valid || lastLow.valid);
  }

//+------------------------------------------------------------------+
//| Validate swing high                                              |
//+------------------------------------------------------------------+
bool IsSwingHigh(const MqlRates &rates[], const int total, const int shift)
  {
   if(shift - InpSwingBarsLeftRight < 1)
      return(false);

   if(shift + InpSwingBarsLeftRight >= total)
      return(false);

   double candidateHigh = rates[shift].high;

   for(int bar = 1; bar <= InpSwingBarsLeftRight; bar++)
     {
      if(rates[shift - bar].high >= candidateHigh)
         return(false);

      if(rates[shift + bar].high >= candidateHigh)
         return(false);
     }

   return(true);
  }

//+------------------------------------------------------------------+
//| Validate swing low                                               |
//+------------------------------------------------------------------+
bool IsSwingLow(const MqlRates &rates[], const int total, const int shift)
  {
   if(shift - InpSwingBarsLeftRight < 1)
      return(false);

   if(shift + InpSwingBarsLeftRight >= total)
      return(false);

   double candidateLow = rates[shift].low;

   for(int bar = 1; bar <= InpSwingBarsLeftRight; bar++)
     {
      if(rates[shift - bar].low <= candidateLow)
         return(false);

      if(rates[shift + bar].low <= candidateLow)
         return(false);
     }

   return(true);
  }

//+------------------------------------------------------------------+
//| Open Buy position                                                |
//+------------------------------------------------------------------+
void TryOpenBuy(const SwingLevel &level, const MqlTick &tick)
  {
   double entryPrice = tick.ask;
   double stopLoss   = CalculateStopLoss(ORDER_TYPE_BUY, entryPrice);
   double takeProfit = CalculateTakeProfit(ORDER_TYPE_BUY, entryPrice);

   if(!AreTradeLevelsValid(ORDER_TYPE_BUY, entryPrice, stopLoss, takeProfit))
      return;

   double volume = CalculateRiskVolume(ORDER_TYPE_BUY, entryPrice, stopLoss);
   if(volume <= 0.0)
      return;

   if(!HasSufficientMargin(ORDER_TYPE_BUY, volume, entryPrice))
      return;

   string comment = BuildTradeComment("B", level);

   ResetLastError();

   bool requestSent = g_trade.Buy(volume,
                                  _Symbol,
                                  0.0,
                                  stopLoss,
                                  takeProfit,
                                  comment);

   if(requestSent && IsTradeResultSuccessful())
     {
      MarkLevelTriggered(level, true);

      PrintFormat("BUY opened. Volume=%.2f, Estimated entry=%.5f, SL=%.5f, TP=%.5f, Swing time=%s",
                  volume,
                  entryPrice,
                  stopLoss,
                  takeProfit,
                  TimeToString(level.time, TIME_DATE | TIME_MINUTES));
     }
   else
     {
      PrintTradeFailure("BUY");
     }
  }

//+------------------------------------------------------------------+
//| Open Sell position                                               |
//+------------------------------------------------------------------+
void TryOpenSell(const SwingLevel &level, const MqlTick &tick)
  {
   double entryPrice = tick.bid;
   double stopLoss   = CalculateStopLoss(ORDER_TYPE_SELL, entryPrice);
   double takeProfit = CalculateTakeProfit(ORDER_TYPE_SELL, entryPrice);

   if(!AreTradeLevelsValid(ORDER_TYPE_SELL, entryPrice, stopLoss, takeProfit))
      return;

   double volume = CalculateRiskVolume(ORDER_TYPE_SELL, entryPrice, stopLoss);
   if(volume <= 0.0)
      return;

   if(!HasSufficientMargin(ORDER_TYPE_SELL, volume, entryPrice))
      return;

   string comment = BuildTradeComment("S", level);

   ResetLastError();

   bool requestSent = g_trade.Sell(volume,
                                   _Symbol,
                                   0.0,
                                   stopLoss,
                                   takeProfit,
                                   comment);

   if(requestSent && IsTradeResultSuccessful())
     {
      MarkLevelTriggered(level, false);

      PrintFormat("SELL opened. Volume=%.2f, Estimated entry=%.5f, SL=%.5f, TP=%.5f, Swing time=%s",
                  volume,
                  entryPrice,
                  stopLoss,
                  takeProfit,
                  TimeToString(level.time, TIME_DATE | TIME_MINUTES));
     }
   else
     {
      PrintTradeFailure("SELL");
     }
  }

//+------------------------------------------------------------------+
//| Calculate initial stop loss                                      |
//+------------------------------------------------------------------+
double CalculateStopLoss(const ENUM_ORDER_TYPE orderType, const double entryPrice)
  {
   double distance = entryPrice * InpStopLossPercent / 100.0;
   double stopLoss = 0.0;

   if(orderType == ORDER_TYPE_BUY)
      stopLoss = entryPrice - distance;
   else
      stopLoss = entryPrice + distance;

   return(NormalizeDouble(stopLoss, _Digits));
  }

//+------------------------------------------------------------------+
//| Calculate initial take profit                                    |
//+------------------------------------------------------------------+
double CalculateTakeProfit(const ENUM_ORDER_TYPE orderType, const double entryPrice)
  {
   if(InpTakeProfitPercent <= 0.0)
      return(0.0);

   double distance   = entryPrice * InpTakeProfitPercent / 100.0;
   double takeProfit = 0.0;

   if(orderType == ORDER_TYPE_BUY)
      takeProfit = entryPrice + distance;
   else
      takeProfit = entryPrice - distance;

   return(NormalizeDouble(takeProfit, _Digits));
  }

//+------------------------------------------------------------------+
//| Validate initial trade levels                                    |
//+------------------------------------------------------------------+
bool AreTradeLevelsValid(const ENUM_ORDER_TYPE orderType,
                         const double entryPrice,
                         const double stopLoss,
                         const double takeProfit)
  {
   if(stopLoss <= 0.0)
     {
      Print("Invalid stop loss value.");
      return(false);
     }

   int stopsLevelPoints = (int)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL);
   double minDistance   = stopsLevelPoints * _Point;

   if(orderType == ORDER_TYPE_BUY)
     {
      if(stopLoss >= entryPrice || (entryPrice - stopLoss) < minDistance)
        {
         Print("BUY stop loss is invalid, too close, or on the incorrect side of entry.");
         return(false);
        }

      if(takeProfit > 0.0 &&
         (takeProfit <= entryPrice || (takeProfit - entryPrice) < minDistance))
        {
         Print("BUY take profit is invalid, too close, or on the incorrect side of entry.");
         return(false);
        }
     }
   else
     {
      if(stopLoss <= entryPrice || (stopLoss - entryPrice) < minDistance)
        {
         Print("SELL stop loss is invalid, too close, or on the incorrect side of entry.");
         return(false);
        }

      if(takeProfit > 0.0 &&
         (takeProfit >= entryPrice || (entryPrice - takeProfit) < minDistance))
        {
         Print("SELL take profit is invalid, too close, or on the incorrect side of entry.");
         return(false);
        }
     }

   return(true);
  }

//+------------------------------------------------------------------+
//| Calculate lot volume based on selected risk method               |
//+------------------------------------------------------------------+
double CalculateRiskVolume(const ENUM_ORDER_TYPE orderType,
                           const double entryPrice,
                           const double stopLoss)
  {
   double riskAmount = 0.0;

   if(InpRiskMode == RISK_PERCENT_EQUITY)
      riskAmount = AccountInfoDouble(ACCOUNT_EQUITY) * InpRiskPercent / 100.0;
   else
      riskAmount = InpRiskMoney;

   if(riskAmount <= 0.0)
      return(0.0);

   double calculatedProfit = 0.0;

   if(!OrderCalcProfit(orderType,
                       _Symbol,
                       1.0,
                       entryPrice,
                       stopLoss,
                       calculatedProfit))
     {
      PrintFormat("OrderCalcProfit failed. Error=%d", GetLastError());
      return(0.0);
     }

   double lossPerLot = MathAbs(calculatedProfit);

   if(lossPerLot <= 0.0)
     {
      Print("Unable to determine loss per lot.");
      return(0.0);
     }

   double rawVolume = riskAmount / lossPerLot;
   double volume    = NormalizeVolumeDown(rawVolume);

   if(volume <= 0.0)
     {
      PrintFormat("Calculated volume is below broker minimum. Raw volume=%.8f",
                  rawVolume);
      return(0.0);
     }

   return(volume);
  }

//+------------------------------------------------------------------+
//| Normalize trade volume down to valid broker step                 |
//+------------------------------------------------------------------+
double NormalizeVolumeDown(const double volume)
  {
   double minVolume = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxVolume = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double volumeStep = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);

   if(minVolume <= 0.0 || maxVolume <= 0.0 || volumeStep <= 0.0)
     {
      Print("Invalid volume configuration supplied by broker.");
      return(0.0);
     }

   double cappedVolume = MathMin(volume, maxVolume);
   double stepCount    = MathFloor((cappedVolume + 1e-12) / volumeStep);
   double normalized   = stepCount * volumeStep;

   normalized = NormalizeDouble(normalized, GetVolumeDigits(volumeStep));

   if(normalized < minVolume)
      return(0.0);

   return(normalized);
  }

//+------------------------------------------------------------------+
//| Determine the number of volume decimals                          |
//+------------------------------------------------------------------+
int GetVolumeDigits(const double volumeStep)
  {
   if(volumeStep >= 1.0)
      return(0);

   int digits = 0;
   double value = volumeStep;

   while(value < 1.0 && digits < 8)
     {
      value *= 10.0;
      digits++;
     }

   return(digits);
  }

//+------------------------------------------------------------------+
//| Verify available free margin                                     |
//+------------------------------------------------------------------+
bool HasSufficientMargin(const ENUM_ORDER_TYPE orderType,
                         const double volume,
                         const double entryPrice)
  {
   double requiredMargin = 0.0;

   if(!OrderCalcMargin(orderType,
                       _Symbol,
                       volume,
                       entryPrice,
                       requiredMargin))
     {
      PrintFormat("OrderCalcMargin failed. Error=%d", GetLastError());
      return(false);
     }

   double freeMargin = AccountInfoDouble(ACCOUNT_MARGIN_FREE);

   if(requiredMargin > freeMargin)
     {
      PrintFormat("Insufficient margin. Required=%.2f, Available=%.2f",
                  requiredMargin,
                  freeMargin);
      return(false);
     }

   return(true);
  }

//+------------------------------------------------------------------+
//| Determine whether a new EA position may be opened                |
//+------------------------------------------------------------------+
bool CanOpenNewPosition()
  {
   bool ownPositionExists = false;
   int totalPositions = PositionsTotal();

   for(int index = 0; index < totalPositions; index++)
     {
      ulong ticket = PositionGetTicket(index);

      if(ticket == 0 || !PositionSelectByTicket(ticket))
         continue;

      if(PositionGetString(POSITION_SYMBOL) != _Symbol)
         continue;

      ulong positionMagic = (ulong)PositionGetInteger(POSITION_MAGIC);

      if(positionMagic == InpMagicNumber)
        {
         ownPositionExists = true;

         if(InpOnePositionOnly)
            return(false);
        }
      else
        {
         ENUM_ACCOUNT_MARGIN_MODE marginMode =
            (ENUM_ACCOUNT_MARGIN_MODE)AccountInfoInteger(ACCOUNT_MARGIN_MODE);

         if(marginMode != ACCOUNT_MARGIN_MODE_RETAIL_HEDGING)
           {
            Print("New entry skipped: another strategy has an existing position on this symbol in a netting account.");
            return(false);
           }
        }
     }

   if(InpOnePositionOnly && ownPositionExists)
      return(false);

   return(true);
  }

//+------------------------------------------------------------------+
//| Check current spread                                             |
//+------------------------------------------------------------------+
bool IsSpreadAcceptable(const MqlTick &tick)
  {
   if(InpMaxSpreadPoints <= 0)
      return(true);

   double spreadPoints = (tick.ask - tick.bid) / _Point;

   if(spreadPoints > InpMaxSpreadPoints)
     {
      PrintFormat("Entry skipped: spread %.1f points exceeds configured maximum of %d points.",
                  spreadPoints,
                  InpMaxSpreadPoints);
      return(false);
     }

   return(true);
  }

//+------------------------------------------------------------------+
//| Manage all positions owned by this EA                            |
//+------------------------------------------------------------------+
void ManageOpenPositions(const MqlTick &tick)
  {
   for(int index = PositionsTotal() - 1; index >= 0; index--)
     {
      ulong ticket = PositionGetTicket(index);

      if(ticket == 0 || !PositionSelectByTicket(ticket))
         continue;

      if(PositionGetString(POSITION_SYMBOL) != _Symbol)
         continue;

      if((ulong)PositionGetInteger(POSITION_MAGIC) != InpMagicNumber)
         continue;

      ManageSinglePosition(ticket, tick);
     }
  }

//+------------------------------------------------------------------+
//| Manage trailing logic for one selected position                  |
//+------------------------------------------------------------------+
void ManageSinglePosition(const ulong ticket, const MqlTick &tick)
  {
   if(!PositionSelectByTicket(ticket))
      return;

   ENUM_POSITION_TYPE positionType =
      (ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE);

   bool isBuy = (positionType == POSITION_TYPE_BUY);

   double openPrice   = PositionGetDouble(POSITION_PRICE_OPEN);
   double currentSL   = PositionGetDouble(POSITION_SL);
   double currentTP   = PositionGetDouble(POSITION_TP);
   double marketPrice = isBuy ? tick.bid : tick.ask;
   double candidateSL = 0.0;

   if(openPrice <= 0.0 || marketPrice <= 0.0)
      return;

   double profitPercent = 0.0;

   if(isBuy)
      profitPercent = ((marketPrice - openPrice) / openPrice) * 100.0;
   else
      profitPercent = ((openPrice - marketPrice) / openPrice) * 100.0;

   if(InpUseBreakEven)
     {
      double breakEvenSL = GetBreakEvenStop(isBuy, openPrice, profitPercent);

      if(IsBetterStop(isBuy, breakEvenSL, candidateSL))
         candidateSL = breakEvenSL;
     }

   if(InpUseClassicTrailing)
     {
      double classicTrailingSL =
         GetClassicTrailingStop(isBuy, marketPrice, profitPercent);

      if(IsBetterStop(isBuy, classicTrailingSL, candidateSL))
         candidateSL = classicTrailingSL;
     }

   if(InpUseMATrailing)
     {
      double maTrailingSL = GetMATrailingStop(isBuy, marketPrice);

      if(IsBetterStop(isBuy, maTrailingSL, candidateSL))
         candidateSL = maTrailingSL;
     }

   if(candidateSL <= 0.0)
      return;

   candidateSL = NormalizeDouble(candidateSL, _Digits);

   if(!CanModifyStop(isBuy,
                     openPrice,
                     marketPrice,
                     currentSL,
                     candidateSL))
      return;

   ResetLastError();

   bool requestSent = g_trade.PositionModify(ticket, candidateSL, currentTP);

   if(!requestSent || !IsTradeResultSuccessful())
     {
      PrintFormat("Position modification failed. Ticket=%I64u, Retcode=%u, Description=%s, Error=%d",
                  ticket,
                  g_trade.ResultRetcode(),
                  g_trade.ResultRetcodeDescription(),
                  GetLastError());
     }
  }

//+------------------------------------------------------------------+
//| Calculate break-even stop                                        |
//+------------------------------------------------------------------+
double GetBreakEvenStop(const bool isBuy,
                        const double openPrice,
                        const double profitPercent)
  {
   if(InpBreakEvenTriggerPercent <= 0.0)
      return(0.0);

   if(profitPercent < InpBreakEvenTriggerPercent)
      return(0.0);

   double offset = InpBreakEvenOffsetPoints * _Point;

   if(isBuy)
      return(openPrice + offset);

   return(openPrice - offset);
  }

//+------------------------------------------------------------------+
//| Calculate classical percentage trailing stop                     |
//+------------------------------------------------------------------+
double GetClassicTrailingStop(const bool isBuy,
                              const double marketPrice,
                              const double profitPercent)
  {
   if(InpTrailingTriggerPercent <= 0.0 ||
      InpTrailingDistancePercent <= 0.0)
      return(0.0);

   if(profitPercent < InpTrailingTriggerPercent)
      return(0.0);

   double distance = marketPrice * InpTrailingDistancePercent / 100.0;

   if(isBuy)
      return(marketPrice - distance);

   return(marketPrice + distance);
  }

//+------------------------------------------------------------------+
//| Calculate moving-average trailing stop                           |
//+------------------------------------------------------------------+
double GetMATrailingStop(const bool isBuy, const double marketPrice)
  {
   if(g_maHandle == INVALID_HANDLE)
      return(0.0);

   if(BarsCalculated(g_maHandle) < InpMAPeriod)
      return(0.0);

   double maBuffer[];
   ArraySetAsSeries(maBuffer, true);

   if(CopyBuffer(g_maHandle, 0, 1, 1, maBuffer) != 1)
      return(0.0);

   double maValue = maBuffer[0];
   double buffer  = InpMABufferPoints * _Point;

   if(isBuy)
     {
      double candidateSL = maValue - buffer;

      if(candidateSL >= marketPrice)
         return(0.0);

      return(candidateSL);
     }

   double candidateSL = maValue + buffer;

   if(candidateSL <= marketPrice)
      return(0.0);

   return(candidateSL);
  }

//+------------------------------------------------------------------+
//| Test whether candidate SL is more protective                     |
//+------------------------------------------------------------------+
bool IsBetterStop(const bool isBuy,
                  const double candidateSL,
                  const double currentBestSL)
  {
   if(candidateSL <= 0.0)
      return(false);

   if(currentBestSL <= 0.0)
      return(true);

   if(isBuy)
      return(candidateSL > currentBestSL);

   return(candidateSL < currentBestSL);
  }

//+------------------------------------------------------------------+
//| Validate whether a stop-loss modification is permissible         |
//+------------------------------------------------------------------+
bool CanModifyStop(const bool isBuy,
                   const double openPrice,
                   const double marketPrice,
                   const double currentSL,
                   const double candidateSL)
  {
   int stopsLevelPoints  = (int)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL);
   int freezeLevelPoints = (int)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_FREEZE_LEVEL);

   double requiredDistance      = MathMax(stopsLevelPoints, freezeLevelPoints) * _Point;
   double trailingStepDistance  = openPrice * InpTrailingStepPercent / 100.0;

   if(isBuy)
     {
      if(candidateSL >= marketPrice)
         return(false);

      if((marketPrice - candidateSL) < requiredDistance)
         return(false);

      if(currentSL > 0.0)
        {
         if(candidateSL <= currentSL)
            return(false);

         if(InpUseClassicTrailing &&
            InpTrailingStepPercent > 0.0 &&
            (candidateSL - currentSL) < trailingStepDistance)
            return(false);
        }
     }
   else
     {
      if(candidateSL <= marketPrice)
         return(false);

      if((candidateSL - marketPrice) < requiredDistance)
         return(false);

      if(currentSL > 0.0)
        {
         if(candidateSL >= currentSL)
            return(false);

         if(InpUseClassicTrailing &&
            InpTrailingStepPercent > 0.0 &&
            (currentSL - candidateSL) < trailingStepDistance)
            return(false);
        }
     }

   return(true);
  }

//+------------------------------------------------------------------+
//| Build persistent state key                                       |
//+------------------------------------------------------------------+
string BuildLevelStateKey(const SwingLevel &level, const bool isHigh)
  {
   string levelType = isHigh ? "H" : "L";
   long pricePoints = (long)MathRound(level.price / _Point);

   return(StringFormat("SBX_%I64u_%s_%d_%s_%I64d_%I64d",
                       InpMagicNumber,
                       _Symbol,
                       (int)InpSignalTimeframe,
                       levelType,
                       (long)level.time,
                       pricePoints));
  }

//+------------------------------------------------------------------+
//| Check whether a swing level was already traded                   |
//+------------------------------------------------------------------+
bool IsLevelTriggered(const SwingLevel &level, const bool isHigh)
  {
   string key = BuildLevelStateKey(level, isHigh);
   return(GlobalVariableCheck(key));
  }

//+------------------------------------------------------------------+
//| Persist triggered swing state                                    |
//+------------------------------------------------------------------+
void MarkLevelTriggered(const SwingLevel &level, const bool isHigh)
  {
   string key = BuildLevelStateKey(level, isHigh);

   ResetLastError();

   if(!GlobalVariableSet(key, (double)TimeCurrent()))
      PrintFormat("Unable to persist breakout level state. Key=%s, Error=%d",
                  key,
                  GetLastError());
  }

//+------------------------------------------------------------------+
//| Delete expired terminal global variables used by this EA         |
//+------------------------------------------------------------------+
void RemoveExpiredPersistentStates()
  {
   if(InpStateRetentionDays <= 0)
      return;

   string prefix = StringFormat("SBX_%I64u_%s_", InpMagicNumber, _Symbol);
   datetime cutoffTime = TimeCurrent() - (InpStateRetentionDays * 86400);

   int totalVariables = GlobalVariablesTotal();

   for(int index = totalVariables - 1; index >= 0; index--)
     {
      string variableName = GlobalVariableName(index);

      if(StringFind(variableName, prefix) != 0)
         continue;

      datetime variableTime = GlobalVariableTime(variableName);

      if(variableTime > 0 && variableTime < cutoffTime)
         GlobalVariableDel(variableName);
     }
  }

//+------------------------------------------------------------------+
//| Create a short order comment (kept well under the broker's       |
//| comment length limit)                                            |
//+------------------------------------------------------------------+
string BuildTradeComment(const string direction, const SwingLevel &level)
  {
   return(StringFormat("SBX%s %s", direction, TimeToString(level.time, TIME_MINUTES)));
  }

//+------------------------------------------------------------------+
//| Determine whether trade server accepted the request              |
//+------------------------------------------------------------------+
bool IsTradeResultSuccessful()
  {
   uint retcode = g_trade.ResultRetcode();

   return(retcode == TRADE_RETCODE_DONE ||
          retcode == TRADE_RETCODE_DONE_PARTIAL ||
          retcode == TRADE_RETCODE_PLACED);
  }

//+------------------------------------------------------------------+
//| Print a standardized trade failure message                       |
//+------------------------------------------------------------------+
void PrintTradeFailure(const string action)
  {
   PrintFormat("%s request failed. Retcode=%u, Description=%s, Error=%d",
               action,
               g_trade.ResultRetcode(),
               g_trade.ResultRetcodeDescription(),
               GetLastError());
  }
//+------------------------------------------------------------------+